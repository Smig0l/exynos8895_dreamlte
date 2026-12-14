# Mainline Linux + Debian on the Samsung Galaxy S8 (Exynos 8895)

This project runs a mainline Linux kernel (7.4-rc5) and Debian trixie on the
Samsung Galaxy S8, international model **SM-G950F** ("dreamlte",
Exynos 8895). It boots from the stock Samsung bootloader with no bootloader
replacement, through [uniLoader](https://github.com/ivoszbg/uniLoader) packed
into a normal Android `boot.img`.

All kernel and uniLoader changes are kept as patch files in `patches/`, on
top of clean upstream checkouts.

## Status (2026-12-12)

| Area | Status | Notes |
|---|---|---|
| Boot via uniLoader | ✅ works | S-Boot → `boot.img` → uniLoader → mainline Image + dtb + initramfs |
| CPUs / RAM | ✅ works | 8 cores (4× A53 = logical cpu0,5,6,7; 4× Mongoose M2 = cpu1-4), 4 GB |
| **CPU frequency scaling** | ✅ works | cpufreq-dt + schedutil through the APM/ACPM firmware (patches 0027–0030; the kernel loads the DVFS plugin). Little 455–1690 MHz, big 741–2314 MHz. [HANDOFF-CPU.md](docs/HANDOFF-CPU.md) §2 |
| CPU idle | ✅ on (short tests) | PSCI core power down for both clusters, MCT broadcast timer (patch 0034); the firmware needs PMU writes around the call and the vendor's boot-time cluster/L2 settings (patch 0035). On from boot (`exynos8895_cpupm.idle=1` in the cmdline). Short soaks pass; **a long run (hours, overnight, docked) is still open**, and two hard freezes happened docked. If it freezes, drop the cmdline option. Cluster power down: first attempt dropped, second (0064/0065) written, off by default, untested. HANDOFF-CPU.md §6, §9 |
| Thermal (TMU) | ✅ works | Multi-probe TMU driver (patch 0031): 13 probes, two-point trim, read-only. Zones big/little/GPU/ISP with step_wise throttling, critical power off at 110/115 °C (patch 0033). Four big cores under full load settle at 2002–2158 MHz, core probes ≤ 105 °C. Power allocator (IPA) on big0 written (0062), untested. HANDOFF-CPU.md §5 |
| Scheduler (EAS) | ✅ works | `capacity-dmips-mhz` M2 1024 / A53 601 (CoreMark on the phone), `dynamic-power-coefficient` 131 / 24 (patch 0032). HANDOFF-CPU.md §4 |
| **Power domains, memory bus (MIF) scaling** | ✅ works (short tests) | The 12 power domains of unused blocks (camera/ISP chain, DSP, G2D, MFC, VPU, audio, IVA, VTS) are off at boot (patches 0048, 0054–0055). MIF devfreq through ACPM 421–1794 MHz, follows the CPUs and the GPU, rate limited (patches 0049–0053, 0056–0057). HANDOFF-CPU.md §7 |
| **Display** | ✅ works, zero copy | KMS driver `exynos8895` (patches 0040–0041; DPU sysmmus + source crop for direct scanout 0076–0077) on S-Boot's DECON0/DSIM pipeline: page flips repoint the DPU DMA at the GPU's buffer, vblank from the DECON frame IRQs (60 Hz). `exynos8895_decon.enable=0` brings simpledrm back. [HANDOFF-DISPLAY.md](docs/HANDOFF-DISPLAY.md) |
| **Brightness + display on/off** | ✅ works | `/sys/class/backlight/panel` (patch 0011): DCS over the DSIM S-Boot left running. See [Screen and buttons](#screen-and-buttons) |
| **HDMI / DisplayPort over USB-C** | ✅ works | DP alt mode (patches 0024–0026, 0043, 0046) and a DP KMS output `DP-1` on DECON2 (0042, 0044–0045, 0047): up to 4K30 or 1080p120 on 2 lanes next to USB 3. [HANDOFF-HDMI.md](docs/HANDOFF-HDMI.md) |
| Touchscreen | ✅ works | s6sy761. After a warm reboot it sometimes missed its boot event; patch 0039 resets it then |
| Buttons | ✅ works | Power: short = display on/off, 2 s hold = power off. Volume = brightness (`s8-displayd`) |
| Power off / reboot | ✅ works | Power off waits for the key release and stays halted while a charger is plugged in (patches 0013–0015) |
| USB gadget | ✅ works | CDC NCM network (always on) + CDC ACM serial (optional, off by default). [HANDOFF-USB.md](docs/HANDOFF-USB.md) |
| **USB-C host, OTG, PD** | ✅ works | S2MM005 driver switches gadget ↔ host, 5 V OTG, PD role swaps; hubs at 5 Gbit/s (patches 0020–0023). [HANDOFF-USBC.md](docs/HANDOFF-USBC.md) |
| microSD | ✅ works | High speed (≈41 MHz). No UHS: no driver to switch the I/O voltage |
| **Debian on internal UFS** | ✅ boots | trixie arm64 on USERDATA (sda24), the default root since 2026-12-06. See [Internal UFS](#internal-ufs) |
| Debian on SD | ✅ boots (fallback) | SD partition 2; used when the UFS root is missing/broken, or with `s8.root=sd` |
| Wi-Fi (BCM4361, PCIe) | ✅ works, with vendor quirks | Scans and joins WPA2, DHCP, DNS, NTP, apt. See [Wi-Fi quirks](#wi-fi-quirks) |
| **Internal UFS** | ✅ works, HS-G3 x2 | Patches 0007–0010, probed at boot, all LUNs/partitions visible. Everything except USERDATA kept read-only by a udev rule |
| GPU (Mali-G71 MP20) | ✅ renders, scales | Panfrost on all 20 cores (patch 0036); devfreq 260–546 MHz through ACPM (0037); throttled at 88 °C (0038). Needs Mesa ≥ 25.3 (this G71 reports ID 0x60a0): Mesa 26.1.6 from trixie-backports gives GLES 3.1 / GL 3.1. Vulkan (PanVK 1.0) needs `PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1` and `PANVK_DEBUG=sync` (`/etc/profile.d/s8-panvk.sh`). GPU power domain off while idle written (0066–0068), untested. [HANDOFF-GPU.md](docs/HANDOFF-GPU.md) |
| **Desktop (sway)** | ✅ works | sway on the panel (`DSI-1`) and the TV (`DP-1`), rendered by Panfrost, touch bar, wvkbd on-screen keyboard, settings applet. Starts at boot (`s8-desktop.service`). See [Desktop](#desktop) |
| **Kiosk (Chromium)** | ✅ works | Fullscreen on the TV at 1080p30, auto-login, panel off while the TV is on. See [Kiosk](#kiosk-chromium) |
| **Battery, charger, charge limit, temperature** | ✅ works | MAX77865 charger + fuel gauge (patches 0016–0017): capacity/voltage/current, limit 80 % → 75 % by default; battery temperature from the AP ADC, charging paused outside 0–50 °C (0058–0060). [HANDOFF-BATTERY.md](docs/HANDOFF-BATTERY.md) |
| **Notification LED** | ✅ works | MAX77865 RGB LED (patch 0018), `s8-ledd`: red = charging, green = full/limit, blinking red = low battery |
| Hardware video (MFC v11) | ❌ not started, studied | H.264/HEVC/VP8/VP9 decode + encode; HANDOFF-GPU.md §9.4 |
| Sensors (accelerometer etc.), screen rotation | ❌ not started | Behind the BCM4774 GPS/sensor hub, see [Next goals](#next-goals) |
| Bluetooth, audio, modem, camera | ❌ not started | |
| PMIC (S2MPS17) driver | ❌ none | uniLoader sets the few LDOs we need before Linux starts |
| RTC | ❌ none | Clock comes from NTP once networked |
| **Watchdog, crash logs** | ✅ tested on phone 2 | Watchdog driver for the 8895 (patches 0073–0074) fed by systemd: a frozen SoC resets after 30 s; soft/hard lockups panic, a panic reboots after 10 s. ramoops 1 MiB write-combined at 0x92000000 (0075) survives warm reboots, panics and watchdog resets; uniLoader passes S-Boot's command line on (uniLoader 0002). `s8-crashlog`, [TESTPLAN-CRASHLOG.md](docs/TESTPLAN-CRASHLOG.md) |
| Suspend | 🟡 s2idle written, untested | `CONFIG_SUSPEND` on: s2idle only (0069–0072). UFS stays active, the charger refuses to sleep while plugged in, wake by power key or USB-C plug. [TESTPLAN-SLEEP.md](docs/TESTPLAN-SLEEP.md). Suspend-to-RAM needs vendor-like PMU wakeup masks + PSCI power_state 0x03000000 (HANDOFF-CPU.md §10) |

Detailed engineering notes per subsystem: status, how it works, hardware
facts, what failed and why, open items.

| File | Covers |
|---|---|
| [HANDOFF-USB.md](docs/HANDOFF-USB.md) | USB PHY + dwc3 gadget, S2MPS17 LDO6/LDO10 from uniLoader, NCM/ACM gadget, optional serial (patches 0001–0003) |
| [HANDOFF-SDCARD.md](docs/HANDOFF-SDCARD.md) | SD card power fix (0004), SD root, card layout |
| [HANDOFF-WIFI.md](docs/HANDOFF-WIFI.md) | Exynos 8895 PCIe host, brcmfmac BCM4361, firmware and CID, Wi-Fi setup (0005–0006) |
| [HANDOFF-UFS.md](docs/HANDOFF-UFS.md) | Internal UFS: hardware, driver choices (0007–0010), bring-up failures, read-only policy, Debian on USERDATA |
| [HANDOFF-DISPLAY.md](docs/HANDOFF-DISPLAY.md) | Zero-copy panel KMS driver (0040–0041), brightness/on-off over the DSIM (0011–0012), `s8-displayd`, power off with a charger, UFS shutdown oops (0013–0015), direct scanout |
| [HANDOFF-BATTERY.md](docs/HANDOFF-BATTERY.md) | MAX77865 charger, fuel gauge, charge limit, RGB LED, `s8-ledd` (0016–0019), battery temperature (0058–0060) |
| [HANDOFF-USBC.md](docs/HANDOFF-USBC.md) | S2MM005 Type-C/PD driver, host/gadget switching, OTG VBUS, PD role swaps, hub results (0020–0023) |
| [HANDOFF-HDMI.md](docs/HANDOFF-HDMI.md) | DP alt mode, orientation and lane mux (0024–0026), DP hardware map and programming sequence, DP KMS output (0042–0047), dptool, tested docks and TVs |
| [HANDOFF-CPU.md](docs/HANDOFF-CPU.md) | ACPM/APM DVFS (0027–0030), EAS, TMU thermal, core idle (0031–0035), power domains and MIF devfreq (0048–0057), power measurements and goals K1–K10, cluster power down and suspend plans |
| [HANDOFF-GPU.md](docs/HANDOFF-GPU.md) | Mali-G71 with Panfrost (0036–0038), fused-off shader cores, Mesa GL/Vulkan, sway on the GPU, power; MFC v11 hardware video study |
| [TESTPLAN-DOCKED.md](docs/TESTPLAN-DOCKED.md) | Ordered phone tests for the docked heat work (0061–0065, `s8-dock-diag`, IPA, charger cap, PMU init, CPD), each with how to undo it |
| [TESTPLAN-SLEEP.md](docs/TESTPLAN-SLEEP.md) | Phone tests for the GPU power domain (0066–0068) and s2idle (0069–0072, `s8-sleep-test`), each with how to undo it |
| [TESTPLAN-SCANOUT.md](docs/TESTPLAN-SCANOUT.md) | Phone tests for direct scanout through the DPU sysmmus with IDMA source crop (0076–0078) and the kiosk's `s8-gbm-linear.so`, with how to undo it |
| [TESTPLAN-CRASHLOG.md](docs/TESTPLAN-CRASHLOG.md) | Phone tests and results for the watchdog, lockup panics, ramoops and which memory survives a reset (0073–0075, uniLoader 0002, `s8-crashlog`) |

## Next goals

The phone is mostly used **docked** (on external power), in **portrait only**
on the panel (landscape is not a goal), driving a TV kiosk.

Done: display (zero-copy KMS, brightness, on/off), battery and charging,
USB-C host/OTG/PD, HDMI over USB-C, CPU frequency/thermal/EAS/idle, MIF
devfreq and unused power domains, GPU with sway. What is still open:

1. **Crash logs that survive a reboot (ramoops).** Done and tested on
   phone 2 (2026-12-14, [TESTPLAN-CRASHLOG.md](docs/TESTPLAN-CRASHLOG.md)):
   a frozen SoC now resets after 30 s (watchdog, 0073–0074), lockups
   panic and a panic reboots after 10 s; ramoops (1 MiB at 0x92000000,
   0075) keeps the console, panic dumps and pmsg over warm reboots,
   panics and watchdog resets, and `systemd-pstore` archives them to
   `/var/lib/systemd/pstore`. The old ramoops "kept nothing" only because
   the initramfs left the console loglevel at 1. Left: the docked
   overnight idle test (K2), so the next freeze leaves its last lines;
   the forced-restart (Vol Down + Power) case is untested.
2. **Lower the idle power floor (kernel).** Goals K1–K10 in
   [HANDOFF-CPU.md](docs/HANDOFF-CPU.md) §8.3. Docked on the TV the phone
   draws ~3.25 W quiet against 1.15 W on the panel alone (K10: what the DP
   output costs; first fix 0061, measure with `s8-dock-diag`, §8.6).
   Written, waiting for the phone: IPA (K6, 0062), charger cap (0063),
   PMU init + cluster power down (K3, 0064/0065, off by default); test
   order and undo steps in [TESTPLAN-DOCKED.md](docs/TESTPLAN-DOCKED.md).
   Also written: GPU domain off when idle (K4, 0066–0068) and s2idle (K7,
   0069–0072), tests in [TESTPLAN-SLEEP.md](docs/TESTPLAN-SLEEP.md).
   K7 deferred (no gain docked). Open: idle long run, docked (K2), big-cluster power down
   (K3, §9), GPU domain off (K4), the power-allocator thermal governor
   (K6), system idle / s2idle (K7, §10), INT/DISP DVFS and clock gating
   (K8), direct scanout of fullscreen clients (K9: done docked, 0076–0078
   + `s8-gbm-linear.so` in the kiosk, see
   [TESTPLAN-SCANOUT.md](docs/TESTPLAN-SCANOUT.md)), MIF from measured
   traffic (needs the BCM/PPMU addresses, HANDOFF-CPU.md §7.5).
3. **Display, full path.** DECON/DSIM initialised by Linux plus an S6E3HA6
   panel driver (mainline has neither): the panel's full brightness range
   and stopping DECON while the panel sleeps. HANDOFF-DISPLAY.md.
4. **HDMI leftovers.** 4 lanes / 4K60 on a pin C adapter, plug B at HBR2,
   retraining after a real link loss, a CMU_DPU1 clock driver.
   HANDOFF-HDMI.md §4.
5. **USB-C / battery leftovers.** USB Ethernet untested, PD above 5 V,
   charger input limit from the PD contract, charger interrupts instead of
   polling, cable type detection. HANDOFF-USBC.md, HANDOFF-BATTERY.md.
6. **On-screen keyboard / touch UI.** The sway session has a touch bar and
   wvkbd. Still to do: a black theme, and for the text console
   `INPUT_MISC` + `INPUT_UINPUT` in `config-dreamlte.sh` (the Terminus
   16x32 console font is already in, 90x92 characters).
7. **GPU and hardware video.** `pd_g3d` runtime PM, the PanVK job faults, a
   quirk for fused-off cores on other units; MFC v11 (0x13CE0000): new
   s5p-mfc variant based on v10, plus CMU_MFC gates, `pd_mfc`, SysMMU and
   the stock `mfc_fw.bin`. HANDOFF-GPU.md §9.
8. **Later: sensor hub (accelerometer → automatic screen rotation).** The
   accelerometer, gyro, compass, light and proximity sensors are not
   reachable from the AP: they hang off the BCM4774 GPS chip, which is also
   the sensor hub, on SPI (vendor DT node `ssp,BCM4773`). In the vendor
   kernel `drivers/sensorhub/brcm/bbdpl/` (BBD) is only a pipe: Android's
   closed `lhd` daemon downloads the chip firmware (embedded in the vendor
   source as `bbd_patch_file_dream*.h`) and runs the link, and `ssp_*`
   decodes the sensor packets. Needed: an 8895 SPI controller + the chip's
   power/wake GPIOs under mainline, a port of `bcm_gps_spi.c` and the SSP
   protocol, and a replacement for `lhd` (its firmware download protocol)
   or the Android binary in an Android runtime. Rotation itself is then
   small: `FRAMEBUFFER_CONSOLE_ROTATION` + `/sys/class/graphics/fbcon/rotate_all`
   (re-applied after VT switches: new VTs start unrotated), or the output
   transform in a Wayland session. No button toggle: rotation should follow
   the sensor only.

## How it boots

```
S-Boot (Samsung, locked to stock, can't be replaced)
  └─ loads boot.img from UFS (your own boot.img, repacked; header kept)
       └─ "kernel" = uniLoader (with Image, dtb and initramfs embedded)
            ├─ enables PMIC LDOs (touch, USB PHY), unlocks the framebuffer
            ├─ adds initrd + LDO readback values to /chosen in the dtb
            └─ jumps to mainline Linux
                 └─ initramfs /init (busybox)
                      ├─ sets up the USB gadget (NCM, optional ACM), telnetd
                      ├─ UFS partition USERDATA with /etc/s8-ufs-root → switch_root
                      ├─ else SD /dev/mmcblk0p2 → switch_root   (s8.root=sd forces this)
                      └─ fallback: stays in busybox, logs to SD p1 s8-logs/
```

Debian then runs systemd-networkd (usb0 + wlp1s0), ssh and wpa_supplicant.

## Repository layout

In git:

```
README.md
docs/           per-subsystem engineering notes (HANDOFF-*.md)
patches/        kernel patches (*.patch), applied only during the build
patches/uniloader/  uniLoader patches
patches/debug/  bring-up patches, not applied by the build (add one with
                EXTRA_PATCHES="patches/debug/NNNN-....patch" sh scripts/build-all.sh)
scripts/        build and setup scripts (see below)
initramfs/init  the initramfs init script
```

Not in git (see `.gitignore`):

```
linux/          torvalds/linux @ d14d00a5fea1 (7.4-rc5+): clean upstream, never edited in place
uniLoader/      ivoszbg/uniLoader @ 667b7696e7fb: clean upstream
busybox/        mirror/busybox @ 1a64f6a20aaf (1.36.1, static arm64 build)
vendor-kernel/  8890q/android_kernel_samsung_universal8895 @ 75a068570871 (lineage-20.0),
                Samsung 4.4 kernel: register/sequence reference, and the
                source of the ACPM DVFS plugin that build-all.sh builds in
                (the four above are fetched by scripts/fetch-sources.sh)
repack/         stock boot.img (from the official firmware or a TWRP backup),
                stockfw/ (downloaded firmware), ufs-backup-*/; never commit
firmware/       Wi-Fi blobs from your phone or the official firmware
                (proprietary, never commit)
out/            build output: uniLoader, ramdisk.cpio.gz, new-boot.img,
                debian-rootfs.tar, userdata.img, tools/ (magiskboot, heimdall)
```

### Patches

| Patch | What it does |
|---|---|
| `0001-phy-exynos5-usbdrd-add-exynos8895.patch` | USB DRD PHY variant (`samsung,exynos8895-usbdrd-phy`), vendor CAL init + tuning, handles the "+4 register shift" on this IP version |
| `0002-usb-dwc3-exynos-add-exynos8895.patch` | dwc3 Exynos glue compatible + clocks |
| `0003-arm64-dts-exynos8895-add-usb.patch` | USB controller + PHY nodes; dreamlte peripheral mode, high speed |
| `0004-arm64-dts-exynos8895-dreamlte-sd-power.patch` | SD card VDD regulator on gpb1-1, UHS disabled |
| `0005-pci-dwc-add-exynos8895-host.patch` | New DWC PCIe glue driver `pcie-exynos8895.c` (channel 0, INTx), WLAN_EN regulator, BAR placement fixups |
| `0006-wifi-brcmfmac-add-bcm4361.patch` | brcmfmac support for BCM4361 (chip 0x4361, PCI 0x441f/0x4420/0x4421) |
| `0007-phy-samsung-ufs-add-exynos8895.patch` | UFS PHY variant (`samsung,exynos8895-ufs-phy`): vendor PMA tables, per-gear HS values, CDR wait |
| `0008-scsi-ufs-exynos-add-exynos8895.patch` | UFS host variant (`samsung,exynos8895-ufs`), FSD-like; EL3 SMU init; `ufs_exynos.max_hs_gear` / `max_lanes` bring-up params |
| `0009-arm64-dts-exynos8895-add-ufs.patch` | UFS host + PHY nodes, dreamlte UFS VCC (gpg0-0) |
| `0010-scsi-ufs-exynos8895-upmcrs-from-unipro.patch` | Power mode change result read from UniPro (8895 doesn't update HCS.UPMCRS), new core `get_upmcrs()` variant op; skip the generic sync pattern mask |
| `0011-backlight-add-s6e3ha6-sboot-dsim-backlight.patch` | Backlight-class driver for the S6E3HA6 panel: AOR brightness and sleep in/out as DCS packets through the DSIM S-Boot left running |
| `0012-arm64-dts-exynos8895-dreamlte-add-panel-backlight.patch` | Its DT node on the DSIM registers |
| `0013-power-reset-add-exynos8895-poweroff.patch` | Power off: waits for the power key release, drops PS_HOLD, stays halted while a charger keeps the PMIC on (power key then boots) |
| `0014-arm64-dts-exynos8895-use-exynos8895-poweroff.patch` | Uses it instead of the generic `syscon-poweroff`; dreamlte power key line |
| `0015-scsi-ufs-exynos8895-keep-core-clk-on-for-hci-gating.patch` | Fixes an oops in UFS shutdown (HCI clock-stop register read after its bus clock was off), which broke power off |
| `0016-mfd-add-max77865-core.patch` | MAX77865 PMIC core: chip ID, regmaps for top level (0x66), charger (0x69), fuel gauge (0x36); charger and LED cells |
| `0017-power-supply-add-max77865-charger.patch` | `max77865-charger` + `max77865-battery` power supplies; charge limit via `charge_control_{start,end}_threshold` and `charge_behaviour` |
| `0018-leds-rgb-add-max77865.patch` | Notification LED as multicolor `rgb:status`, hardware blink for the `timer` trigger |
| `0019-arm64-dts-exynos8895-dreamlte-add-max77865.patch` | USI13 in I2C1 mode, `hsi2c_32`, `pmic@66` |
| `0020-phy-exynos5-usbdrd-exynos8895-host-mode.patch` | USB PHY `.set_mode`: D+/D- pull-downs and vendor host tuning in host mode |
| `0021-power-supply-max77865-add-otg-vbus-regulator.patch` | Charger boost as the `usb-otg-vbus` regulator (5 V for OTG devices) |
| `0022-usb-typec-add-s2mm005.patch` | S2MM005 Type-C/PD driver: USB role switch, VBUS, typec port; power negotiation start |
| `0023-arm64-dts-exynos8895-dreamlte-usb-c-dual-role.patch` | USI12 I2C1 + `hsi2c_30` + `typec@33` with a `usb-c-connector`, dwc3 dual role, OTG regulator |
| `0024-phy-exynos5-usbdrd-exynos8895-typec-orientation-and-dp-lanes.patch` | Plug orientation (USB 3 on PHY port 0 or 1), USB/DP lane mux for pin C/D/E, CR-port override retry |
| `0025-usb-typec-s2mm005-orientation-and-displayport-alt-mode.patch` | Orientation from the CCIC, DP alt mode entry (Discover → Enter Mode → Status → Configure), pin choice, HPD |
| `0026-arm64-dts-exynos8895-dreamlte-usb-c-ss-lanes-to-phy.patch` | SuperSpeed lanes from the connector to the PHY |
| `0027-mailbox-exynos-add-exynos8895.patch` | AP→APM mailbox (`samsung,exynos8895-mbox`): Exynos850 layout, optional pclk |
| `0028-firmware-samsung-acpm-add-exynos8895.patch` | ACPM IPC for the 8895 (initdata 0x2850) + loader for the DVFS plugin (`exynos8895_acpm_dvfs.fw`, built in) |
| `0029-clk-samsung-acpm-add-exynos8895.patch` | ACPM DVFS clocks; CPU rates read back from the cluster PLLs (firmware FREQ_GET returns 0) |
| `0030-arm64-dts-exynos8895-add-acpm-and-cpu-opp-tables.patch` | Mailbox, APM SRAM, ACPM node, CPU clocks + OPP tables (top levels turbo-mode) |
| `0031-thermal-samsung-add-exynos8895-tmu.patch` | Multi-probe TMU driver (+ binding): one thermal sensor per probe, two-point trim, read-only, polled zones |
| `0032-arm64-dts-exynos8895-add-cpu-capacity-and-energy-model.patch` | `capacity-dmips-mhz` (1024 / 601) and `dynamic-power-coefficient` (131 / 24) for EAS |
| `0033-arm64-dts-exynos8895-add-tmu-and-thermal-zones.patch` | Both TMUs, 9 thermal zones with cpufreq cooling and critical trips; drops turbo-mode (full clock range) |
| `0034-arm64-dts-exynos8895-add-cpu-idle-states.patch` | PSCI core power-down idle states (vendor latencies), `local-timer-stop` |
| `0035-soc-samsung-add-exynos8895-cpu-power-down-handshake.patch` | CPU PM notifier: clears the PMU core configuration (and the big-core droop detector) around PSCI core power down, as the vendor does; without it idle hangs the boot |
| `0036-arm64-dts-exynos8895-add-mali-g71-gpu.patch` | `gpu@13900000` (Mali-G71, Panfrost), IRQs, ACPM `DVFS_G3D` clock |
| `0037-arm64-dts-exynos8895-add-gpu-opp-table.patch` | GPU OPPs 260–546 MHz (devfreq), `#cooling-cells` |
| `0038-arm64-dts-exynos8895-throttle-the-gpu.patch` | Passive trip at 88 °C on the GPU zone, cooling map to the GPU devfreq |
| `0039-input-s6sy761-reset-the-controller-if-it-missed-the-boot-event.patch` | Touch: software reset + wait when the boot-complete event is missing (warm reboot, placeholder supplies), as the vendor driver does |
| `0040-drm-add-exynos8895-zero-copy-kms-for-the-sboot-panel.patch` | DRM driver `exynos8895` for the panel: keeps S-Boot's DECON0/DSIM/panel setup, page flips repoint DPU DMA G0 + DECON shadow update, vblank from the frame IRQs, GEM DMA (CMA) buffers, removes simpledrm |
| `0041-arm64-dts-exynos8895-dreamlte-add-the-panel-kms-node.patch` | Its DT node: DECON0 + G0 registers, SPI 143/144, S-Boot's framebuffer as the "off" buffer |
| `0042-drm-exynos8895-add-the-displayport-output.patch` | DP output: DECON2 + DPP G1 + DP TX as a second CRTC (`DP-1`) of the `exynos8895` DRM device; LDO37, AUX/EDID, link training, PLL_DPU |
| `0043-usb-typec-s2mm005-report-displayport-hpd-to-drm.patch` | HPD from the Type-C chip to DRM (`drm_connector_oob_hotplug_event()`) |
| `0044-arm64-dts-exynos8895-dreamlte-add-the-displayport-output.patch` | DP output on the display controller node, `displayport` phandle in the USB-C connector |
| `0045-drm-exynos8895-dp-4-lanes-link-retraining-debugfs.patch` | 4 lanes, HBR2 modes, retraining on IRQ_HPD, `exynos_dp_link` debugfs |
| `0046-usb-typec-s2mm005-data-role-from-the-chip-dr-swap.patch` | Data role from the chip (IS_DFP): a dock attached at boot enters DP mode; DR_Swap requests |
| `0047-drm-exynos8895-prime-import-without-swiotlb.patch` | PRIME import of contiguous buffers below 4 GiB without swiotlb (sway scans out Panfrost buffers on the TV) |
| `0048-arm64-dts-exynos8895-power-domains-of-unused-blocks.patch` | `exynos5433-pd` nodes for cam, isphq, isplp, srdz, dcam, dsp, g2d, mfc, vpu: genpd turns them off at boot |
| `0049-firmware-acpm-clk-exynos8895-mif-constraints-and-rate.patch` | ACPM op for the MIF→INT constraint table (channel 1), sent by clk-acpm at probe; MIF rate read back from PLL_MIF |
| `0050-pm-devfreq-exynos-bus-follow-cpufreq-as-passive-parent.patch` | exynos-bus: `samsung,cpufreq-parent` (passive governor, cpufreq as parent) |
| `0051-arm64-dts-exynos8895-mif-devfreq-following-the-cpus.patch` | MIF OPP table 421–1794 MHz, `bus-mif` node, `required-opps` on every CPU OPP (ECT MINLOCK) |
| `0052-pm-devfreq-exynos-bus-minimum-rate-votes.patch` | exynos-bus: `samsung,devfreq-voters` + `samsung,voter-levels`, PM QoS minimum from other devfreq devices (applied from a work item) |
| `0053-arm64-dts-exynos8895-let-the-gpu-raise-the-mif-minimum.patch` | GPU 260/338/385/455/546 MHz → MIF ≥ 421/1014/1352/1540/1794 MHz |
| `0054-pmdomain-samsung-exynos8895-abox-iva-vts-domains.patch` | `samsung,exynos8895-pd-{abox,iva,vts}`: the vendor step before power-off on a second reg range |
| `0055-arm64-dts-exynos8895-abox-iva-vts-power-domains.patch` | The abox, iva and vts domains: genpd turns them off at late init |
| `0056-pm-devfreq-exynos-bus-limit-how-often-the-rate-changes.patch` | exynos-bus: `samsung,min-switch-interval-ms`, `samsung,down-hold-ms` |
| `0057-arm64-dts-exynos8895-rate-limit-the-mif-bus.patch` | MIF: at most one change per 20 ms, decreases held 100 ms (the rare DP underruns came with MIF switches) |
| `0058-iio-adc-exynos-add-the-exynos8895-adc.patch` | `samsung,exynos8895-adc` (v3 reset sequence, result at +0x08, 12 channels) |
| `0059-arm64-dts-exynos8895-adc-battery-and-charger-thermistors.patch` | ADC node, battery and charger thermistors as thermal zones (hot 50 / 46 °C) |
| `0060-power-supply-max77865-battery-temperature-and-charging-limits.patch` | Battery `temp`/`health`, charging paused outside 0–50 °C, temperature written to the fuel gauge |
| `0061-drm-exynos8895-stop-panel-frames-while-the-panel-is-off.patch` | Panel output off (TV docked): DECON0's TE trigger masked, no more 60 Hz frames into the sleeping panel (~1 GB/s of reads). `exynos8895_decon.panel_off_stop=0` for the old behaviour. **Not yet tested on the phone** |
| `0062-arm64-dts-exynos8895-power-allocator-on-the-big0-zone.patch` | big0 zone for IPA: switch on 70 °C, control 83 °C, big + little + GPU as power actors, GPU energy model (vendor coefficient 625), `sustainable-power` 500. Untested |
| `0063-power-supply-max77865-cap-the-charge-current-while-the-charger-is-hot.patch` | Charger thermistor 46 °C → charge current capped at `hot_charge_ua` (500 mA) until 44 °C (vendor `chg_high_temp`; input limit left alone). Untested |
| `0064-firmware-psci-let-platform-code-pick-the-suspend-power-state.patch` | `psci_set_suspend_override()`: platform code may replace the power_state of a context-losing suspend (cluster state from the last core) |
| `0065-soc-samsung-exynos8895-cpupm-vendor-pmu-init-and-big-cluster-power-down.patch` | Vendor `pmucal_lpm_init` PMU values compared at boot, applied with `exynos8895_cpupm.lpm_init=1`; big-cluster power down, off unless `exynos8895_cpupm.cpd=1`. Untested |
| `0066-pmdomain-samsung-exynos8895-g3d-domain.patch` | `samsung,exynos8895-pd-g3d`: the vendor CMU_G3D steps around power on/off (PLL_G3D, bus mux), values restored from before power-off; `exynos_pm_domains.g3d_off=0` keeps it on. Untested |
| `0067-pm-devfreq-hold-target-changes-while-the-device-is-suspended.patch` | devfreq: no target change while the device is suspended (thermal QoS would send ACPM g3d requests with pd_g3d off); resume rate clamped to the range |
| `0068-arm64-dts-exynos8895-gpu-power-domain.patch` | `pd_g3d` as the GPU's domain; `opp-suspend` on 260 MHz so the GPU's MIF vote drops while it sleeps |
| `0069-scsi-ufs-exynos8895-keep-the-link-active-in-system-sleep.patch` | UFS: system sleep keeps the link, device and clocks up (spm_lvl 0, no ufshcd_system_suspend): hibern8 is untested |
| `0070-power-supply-max77865-system-sleep.patch` | Charger refuses system sleep while plugged in (`sleep_on_charger=1` overrides); poll stopped across sleep on battery |
| `0071-usb-typec-s2mm005-system-sleep.patch` | Type-C: poll work stopped across sleep, one read on resume |
| `0072-arm64-dts-exynos8895-dreamlte-usb-c-wakes-the-system.patch` | `wakeup-source` on the S2MM005: plugging a cable or dock wakes the phone |
| `0073-watchdog-s3c2410_wdt-add-exynos8895.patch` | Watchdog variant `samsung,exynos8895-wdt`: Exynos7 PMU registers with bit 24, as the vendor kernel |
| `0074-arm64-dts-exynos8895-add-the-watchdog.patch` | PERIS WDT_CLUSTER1 at 0x10060000 (SPI 454, OSCCLK counter clock) |
| `0075-arm64-dts-exynos8895-dreamlte-larger-ramoops.patch` | ramoops 1 MiB write-combined at 0x92000000 (6 × 64 KiB dumps, console 512 KiB, pmsg 128 KiB) |
| `debug/0011-…-bringup-debug.patch` | Not applied by the build. UFS bring-up knobs (`probe_enable`, `skip_smc`) and `8895dbg:` markers |
| `uniloader/0001-dreamlte-enable-usb-phy-ldos.patch` | Enables S2MPS17 LDO6/LDO10 (USB PHY supplies), passes values to Linux via `/chosen` |
| `uniloader/0002-dreamlte-pass-the-sboot-dtb-and-bootargs-to-linux.patch` | Keeps x0-x3 at entry; S-Boot's command line and dtb in `/chosen/uniloader,sboot-*` (TESTPLAN-CRASHLOG.md) |

Patches carry `Assisted-by:` tags and no AI `Signed-off-by:` (per
`Documentation/process/coding-assistants.rst`). Only the human submitter
adds a Signed-off-by.

### Scripts

| Script | Purpose |
|---|---|
| `scripts/fetch-sources.sh` | Shallow-fetches linux, uniLoader, busybox (and with `--with-vendor` the vendor kernel) at the pinned commits |
| `scripts/build-busybox.sh` | Static arm64 busybox build (`build-all.sh` runs it when needed) |
| `scripts/config-dreamlte.sh` | Generates the trimmed, all-built-in kernel config in `linux/out/.config` |
| `scripts/build-all.sh` | Applies patches → kernel → initramfs → uniLoader → unapplies patches |
| `scripts/repack.sh` | Puts `out/uniLoader` into your stock `boot.img` (header kept) → `out/new-boot.img`, and checks it. Fetches magiskboot (Magisk v21.4, sha256-checked) on first use |
| `scripts/make-initramfs.sh` | Packs busybox + `initramfs/init` into `out/ramdisk.cpio.gz` |
| `scripts/build-rootfs.sh` | Builds `out/debian-rootfs.tar` (Debian trixie arm64 minbase) with mmdebstrap |
| `scripts/install-wifi-firmware.sh` | Installs the phone's BCM4361 firmware under brcmfmac's file names (`NVRAM=<file>` if the CID is unknown) |
| `scripts/fetch-stock-fw.sh` | Downloads the official SM-G950F firmware with samloader and runs `extract-stock-fw.sh` on its AP file. See [Inputs from the official firmware](#inputs-from-the-official-firmware) |
| `scripts/extract-stock-fw.sh` | Takes `boot.img` and the Wi-Fi blobs out of an official `AP_*.tar.md5` (no root, no phone). Tested with G950FXXUCDZE7 |
| `scripts/twrp-write-userdata.sh` | Writes `out/userdata.img` (and with `BOOT=` a boot image) from TWRP over adb in 256 MiB chunks, sha256-checked on the phone, resumable. Route A of step 6 |
| `scripts/build-heimdall.sh` | Builds heimdall v2.2.2 (Grimler's fork, command line only) → `out/tools/heimdall` |
| `scripts/rootfs-files/brcmfmac-bind.service` | Re-binds brcmfmac once the rootfs (and firmware) is mounted |
| `scripts/rootfs-files/s8-displayd.c`, `.service` | Power key (short = display on/off, hold = power off), volume = brightness, idle dim/off. Built static by `build-rootfs.sh` |
| `scripts/rootfs-files/s8-desktop`, `s8-desktop.service` | Starts the sway desktop on tty1 (seatd, GLES on Panfrost or pixman). Installed and enabled |
| `scripts/rootfs-files/s8-panvk.sh` | `/etc/profile.d`: Vulkan on PanVK (`VK_ICD_FILENAMES`, `PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1`, `PANVK_DEBUG=sync`) |
| `scripts/rootfs-files/s8-kiosk`, `s8-kiosk.conf`, `s8-kiosk-login`, `s8-panel-auto` | Chromium kiosk started by sway, auto-login over DevTools, panel off while the TV is on (see [Kiosk](#kiosk-chromium)) |
| `scripts/rootfs-files/90-s8-thermal.rules` | udev: the big0 thermal zone on the power allocator (IPA, patch 0062) |
| `scripts/rootfs-files/s8-crashlog`, `10-s8-watchdog.conf` | Crash logs: S-Boot command line, reset reason, pstore files; arms a ramoops marker, triggers a warm/panic/watchdog reset and checks what survived (TESTPLAN-CRASHLOG.md). systemd drop-in that feeds the watchdog (30 s) |
| `scripts/rootfs-files/s8-dock-diag` | Docked power/heat A/B in one run: kiosk, Chromium stopped, panel frames on/off, TV output off; power, clocks, idle, temperatures, IRQs per step (HANDOFF-CPU.md §8.6) |
| `scripts/rootfs-files/70-usb-ethernet.network`, `60-wlan.network`, `wpa_supplicant-wlp1s0.conf` | DHCP on USB Ethernet (metric 100) and Wi-Fi; wpa_supplicant config with no networks |
| `scripts/rootfs-files/s8-sway.conf`, `s8-bar`, `s8-settings` | sway config (`/etc/s8/sway.conf`: panel scale 3, `DP-1` to its right, touch on the panel), the bar status with tap buttons, and the display/Wi-Fi/network settings applet |
| `scripts/rootfs-files/s8-ledd.c`, `.service`, `90-s8-charge-limit.rules` | Notification LED daemon; charge limit 80/75 % and 1.8 A input limit at boot |
| `scripts/rootfs-files/10-s8-powerkey.conf` | logind drop-in: leave the power key to `s8-displayd` (5 s hold = power off as a fallback) |
| `scripts/rootfs-files/60-ufs-readonly.rules` | udev: all UFS partitions read-only except USERDATA (the Debian root) |
| `scripts/make-ufs-image.sh` | Builds `out/userdata.img` (sparse ext4, for Download mode) and `out/debian-ufs-rootfs.tar` (for TWRP) from the rootfs tarball, with UFS fstab, marker, Wi-Fi firmware and first-boot grow; no root needed |
| `scripts/rootfs-files/s8-growfs.service` | First boot of the UFS image: grows the filesystem to the whole USERDATA, once |
| `scripts/backup-ufs-partitions.sh` | Run on the PC: read-only copy of every small UFS partition (EFS, PARAM, boot LUs) over ssh |
| `scripts/ufs-install-rootfs.sh` | Run on the phone: backup of small UFS partitions, then copies the running SD root onto USERDATA (SD → UFS migration) |
| `scripts/dptool.c`, `scripts/dpu-m0-read.sh` | Run on the phone: DisplayPort bring-up from userspace (PHY, AUX/DPCD, training) and a read-only dump of the display blocks. Research tools, HANDOFF-HDMI.md |
| `scripts/acpm-tool.py` | Run on the phone: ACPM messages by hand through `/dev/mem` (MIF/INT clock registers, channel table, MIF constraint table, MIF rate). Research tool, HANDOFF-CPU.md §7.3 |
| `scripts/ect-parse.py` | Prints the DVFS levels and MINLOCK tables of the ECT inside an S-Boot image (`/dev/sdb` copied from the phone) |

## Prerequisites

### Build host

Tested on **Debian 13 (trixie) under WSL2** on Windows, 8 cores. A full
kernel build takes about 6 minutes. Any recent Debian/Ubuntu x86_64 machine
works, including a cloud VM: nothing in the build needs the phone or files
from it. About 5 GB of disk is enough (sources are fetched shallow).

```sh
sudo apt install build-essential git bc bison flex libssl-dev libelf-dev \
    gcc-aarch64-linux-gnu device-tree-compiler cpio gzip python3 unzip curl \
    mmdebstrap qemu-user-static binfmt-support \
    dosfstools e2fsprogs lz4 android-sdk-libsparse-utils \
    picocom telnet openssh-client
```

- `gcc-aarch64-linux-gnu`: cross compiler for kernel, busybox and uniLoader
  (tested with GCC 14.2 and 13.3).
- `mmdebstrap qemu-user-static binfmt-support`: only for building the
  Debian rootfs.
- `adb` (Android platform-tools): only for pulling the Wi-Fi firmware from
  TWRP.
- `lz4 android-sdk-libsparse-utils`: unpacking the official firmware
  (`lz4`, `simg2img`) and building the UFS image (`img2simg`).
- **samloader** ([samloader-rs](https://github.com/topjohnwu/samloader-rs),
  tested 2.0.0): downloads the official firmware from Samsung's servers
  (no account, no IMEI) **and** flashes in Download mode. Install with
  Rust's cargo; a current toolchain from [rustup](https://rustup.rs) is
  tested (Debian's `cargo` 1.85 meets the 2024 edition, but is untested):
  ```sh
  cargo install samloader --version 2.0.0 --locked    # → ~/.cargo/bin/samloader
  sudo ~/.cargo/bin/samloader fix-usb                 # udev rule: Download mode without root
  ```
  samloader 2.0.0 asks Samsung's server for the firmware over HTTPS, but
  downloads the file itself over **plain HTTP**
  (`http://cloud-neofussvr.samsungmobile.com/`, hard-coded in the
  `samloader-fus` crate). Behind a proxy that only forwards HTTPS, the
  download hangs with a 0-byte `.zip.part`. The server also answers on
  HTTPS: change that one URL in `samloader-fus-2.0.0/src/fusclient.rs` to
  `https://`, build samloader against the changed crate, and pass it with
  `SAMLOADER=<path> sh scripts/fetch-stock-fw.sh`.
- **heimdall** (alternative flasher,
  [Grimler's fork](https://git.sr.ht/~grimler/Heimdall)): either Debian's
  package (`sudo apt install heimdall-flash`, 2.1.0), or v2.2.2 built from
  source with `sh scripts/build-heimdall.sh` (→ `out/tools/heimdall`, needs
  `cmake libusb-1.0-0-dev zlib1g-dev`).
- **magiskboot** to repack `boot.img`: `scripts/repack.sh` downloads
  Magisk v21.4 and checks its sha256 itself. Its x86 `magiskboot` is a static
  i386 binary, so the host kernel needs 32-bit support (default on
  Debian/Ubuntu and WSL2).
- **WSL2 only:** [usbipd-win](https://github.com/dorssel/usbipd-win) on
  Windows to pass the phone (USB gadget, or Download mode, which shows up
  as a different device with its own bus ID) or an SD card reader into WSL:
  `usbipd attach --wsl --busid <BUSID>` from an admin PowerShell. Without it,
  use the phone from Windows directly (COM port / UsbNcm network adapter;
  Odin for flashing, see step 6).

#### Other build hosts (tested in a cloud VM)

Every step that doesn't need the phone was also run on **Ubuntu 24.04 in a
cloud VM** (4 cores, GCC 13.3), from a fresh clone: `fetch-sources.sh`,
`build-all.sh` (≈11 min, no compiler warnings from the patched code),
`build-rootfs.sh`, `make-ufs-image.sh`, `fetch-stock-fw.sh` and
`repack.sh`. What a host that isn't Debian 13 needs on top of the list
above:

- **Debian's archive keys** for `build-rootfs.sh`: mmdebstrap fails with
  `NO_PUBKEY` on Ubuntu until `debian-archive-keyring` is installed.
- **qemu binfmt in a container:** if `/proc/sys/fs/binfmt_misc/` has no
  `qemu-aarch64` entry (no systemd to register it), register it by hand
  before `build-rootfs.sh`:
  `cat /usr/lib/binfmt.d/qemu-aarch64.conf > /proc/sys/fs/binfmt_misc/register`.
- **e2fsprogs ≥ 1.47.1 with libarchive** for `make-ufs-image.sh`, which
  builds the filesystem straight from the tar (`mke2fs -d file.tar`).
  Ubuntu 24.04 ships 1.47.0, which fails with `Not a directory while
  populating file system`. A self-built e2fsprogs works (tested 1.47.3).
  Two things to know when building it:
  - Configure it `--with-libarchive` (needs `libarchive-dev`), otherwise
    `mke2fs` stops with `you need to compile e2fsprogs without
    --without-libarchive`.
  - Keep NLS on (no `--disable-nls`) and run with a UTF-8 locale
    (`LC_ALL=C.UTF-8`). Without NLS, `mke2fs` never calls `setlocale()`
    and stops at the ca-certificates symlink with a non-ASCII name
    (`…Főtanúsítvány.pem`): `Linkname can't be converted from UTF-8 to
    current locale`.

  Put it first in `PATH` (both `mke2fs` and `e2fsck`) and run
  `MKE2FS_CONFIG=/etc/mke2fs.conf sh scripts/make-ufs-image.sh`.
  Don't build the image by unpacking the tar into a directory with a tar
  that rewrites absolute symlinks for safety: `/etc/alternatives/*`,
  `/dev/fd` and the like end up as plain files, and `e2fsck` won't notice.

### Phone

- SM-G950F with an **unlocked bootloader** (OEM unlock) and **TWRP**:
  route A of step 6 (TWRP + adb, tested) needs nothing else, not even a
  working screen or an SD card. Download mode alone (route B) only got
  BOOT flashed so far.
- Samsung's **official SM-G950F firmware**, downloaded by
  `scripts/fetch-stock-fw.sh`: it provides the `boot.img` template (header
  and DTBH section are reused for every image built here) and the Wi-Fi
  blobs. Tested with G950FXXUCDZE7 (download, extraction, repack; not yet
  flashed). The alternative is a TWRP backup of Boot (put it at
  `repack/boot.img`) and the Wi-Fi blobs pulled with adb (step 5).
- Strongly recommended: a backup of **EFS** (IMEI/calibration data) stored
  off the phone: TWRP backup beforehand, or `scripts/backup-ufs-partitions.sh`
  from Debian after the first boot (it only reads).
- A microSD card is **optional**: a rescue root, or Debian without touching
  UFS (step 8).
- For Wi-Fi: the module's CID (step 5). It is only readable from Android
  (`/data/vendor/conn/.cid.info`); without it, try the nvram files by hand.

## Quick start (fresh machine or cloud VM)

```sh
git clone <this repo> s8 && cd s8
sh scripts/fetch-sources.sh --with-vendor   # linux, uniLoader, busybox, vendor kernel (ACPM DVFS plugin)
mkdir -p out && sh scripts/build-all.sh 2>&1 | tee out/build.log
sh scripts/fetch-stock-fw.sh                   # official firmware → repack/boot.img, Wi-Fi blobs
sh scripts/repack.sh repack/boot.img           # → out/new-boot.img
sudo sh scripts/build-rootfs.sh                # → out/debian-rootfs.tar
CID=<your cid> sh scripts/make-ufs-image.sh    # → out/userdata.img
# phone in TWRP (adb lists it as "recovery"):
BOOT=out/new-boot.img sh scripts/twrp-write-userdata.sh && adb reboot
```

Details: firmware (step 5), install routes (step 6), SD card (step 8).

`--with-vendor` is needed only on the machine that builds the kernel:
`build-all.sh` takes the ACPM DVFS plugin
(`vendor-kernel/firmware/exynos8895_acpm_dvfs.fw.ihex`) from it. Nothing
on the phone depends on it.

**Another phone.** The kernel and the root tar are the same for every
SM-G950F; three things are per unit:

- **EFS backup first**: in TWRP over adb, no screen needed
  (`adb exec-out 'dd if=/dev/block/sda3' > EFS.img`, then compare
  `sha256sum` on both sides; check the partition name in
  `/sys/class/block/sda3/uevent`).
- **Wi-Fi CID**: `adb shell cat /data/vendor/conn/.cid.info` in TWRP, then
  `make-ufs-image.sh` again with it. Both phones tested so far have
  `semco_sem_r02j_e32_b0`.
- **GPU fuse**: patch 0036 powers all 20 shader cores, as on the units
  tested, where the dead-core fuse is 0. Check after the first boot that
  the word at 0x1000A024 (0x1000903C if the chipid lot at 0x10000004 bits
  [19:0] is 0x3A8D3) has bits [27:8] clear; see HANDOFF-GPU.md, "Fused-off
  shader cores".

A stock boot.img of that phone (`adb exec-out 'dd if=/dev/block/sda7'`)
can serve as the `repack.sh` template, so the image matches its
bootloader. The root password is the default `s8debian` unless
`build-rootfs.sh` ran with `ROOTPW=`.

## Getting the sources

```sh
sh scripts/fetch-sources.sh --with-vendor   # the vendor kernel is needed: build-all.sh takes the ACPM DVFS plugin from it
```

The commits are pinned in the script; it fetches each one with `--depth 1`.
`linux/` and `uniLoader/` must have **no local changes**. `build-all.sh`
refuses to run otherwise.

## Building

### 1. busybox (once)

```sh
sh scripts/build-busybox.sh
```

`build-all.sh` runs this by itself if `busybox/busybox` does not exist yet.

### 2. Kernel + initramfs + uniLoader

```sh
sh scripts/build-all.sh 2>&1 | tee out/build.log
```

- The kernel config is generated on the first run. After changing
  `scripts/config-dreamlte.sh`, regenerate it with `rm linux/out/.config`
  before building.
- The USB serial console is off by default. To include it:
  `USB_SERIAL=1 sh scripts/build-all.sh`. It can also be enabled with
  `s8.usbserial=1` on the kernel command line, which is set by `CMDLINE` in
  `config-dreamlte.sh`.
- On exit (success or failure), the patches are removed again from
  `linux/` and `uniLoader/`.

Result: `out/uniLoader` (kernel Image, dtb and initramfs embedded).

### 3. Repack into boot.img

```sh
sh scripts/repack.sh repack/boot.img        # → out/new-boot.img (or give a 2nd arg)
```

The script checks the result: `KERNEL_FMT [raw]`, the original `EXTRA_SZ`,
and `cat kernel kernel_dtb` identical to `out/uniLoader`. magiskboot splits
off the dtb it finds inside uniLoader; that is harmless.

`EXTRA_SZ` (the Samsung DTBH section) depends on the boot.img the image is
built from: **468992** in this phone's TWRP backup, **1142784** in the
official G950FXXUCDZE7 boot.img. The script only checks that the size is
kept from the input image, so it does not notice the difference. uniLoader
brings its own dtb, so this probably does not matter, but the S-Boot on the
phone may be older than the firmware used as the template. Compare both
headers (`magiskboot unpack`) before the first flash of an image built from
the official firmware.

### 4. Debian rootfs

```sh
sudo sh scripts/build-rootfs.sh          # → out/debian-rootfs.tar (~4 min)
                                         # ROOTPW=... to set the root password
```

This tarball is the generic root. Step 6 turns it into the UFS image; the
optional SD card (step 8) takes it as is.

### 5. Wi-Fi firmware (proprietary, from your own phone)

The BCM4361 firmware is not in Debian or linux-firmware, and must never be
redistributed. Get the blobs once into `firmware/wifi/wifi/`, plus the CID
(the Wi-Fi module ID that picks the nvram file):

```sh
# phone in TWRP, Mount → System:
adb pull /system/vendor/etc/wifi firmware/wifi/
adb shell cat /data/vendor/conn/.cid.info      # e.g. semco_sem_r02j_e32_b0
```

Or take them from the official firmware (next section); that needs neither
TWRP nor Android on the phone. Step 6 installs them into the image
(`CID=...` or `NVRAM=...`); for an SD root use
`sudo sh scripts/install-wifi-firmware.sh firmware/wifi/wifi <cid> /mnt`.
The files end up as `brcmfmac4361-pcie.bin`,
`brcmfmac4361-pcie.samsung,dreamlte.txt` (+ `brcmfmac4361-pcie.txt`
symlink) and `brcmfmac4361-pcie.clm_blob` in `/lib/firmware/brcm/`.
Other install routes (over ssh, from TWRP) are in docs/HANDOFF-WIFI.md.

### Inputs from the official firmware

> **Status: tested with a real package, not yet flashed.** On 2026-12-06,
> `fetch-stock-fw.sh` downloaded G950FXXUCDZE7/G950FOXMCDUD1/G950FXXUCDUD1
> (XEU, ≈4 GB, ≈3 min) with samloader 2.0.0 (see the HTTP note under
> prerequisites). `extract-stock-fw.sh` checked the md5 and wrote
> `repack/boot.img` and every file of `/vendor/etc/wifi` (`bcmdhd_sta.bin_b0`/`_b2`,
> `bcmdhd_clm.blob`, all `nvram.txt_*`). `repack.sh` built `new-boot.img` from it
> (`EXTRA_SZ` differs from the TWRP backup, see step 3). No image from the
> official firmware has been booted yet; the TWRP/adb route is the one
> tested on the phone.

Two inputs normally come from your own phone: `repack/boot.img` (only its
header and Samsung DTBH `extra` section are used, the kernel is replaced by
uniLoader) and the Wi-Fi blobs. Both are also in Samsung's official
SM-G950F firmware, so neither a running Android nor a TWRP backup is
needed:

```sh
samloader check-update -m SM-G950F -r XEU      # e.g. G950FXXUCDZE7/G950FOXMCDUD1/...
sh scripts/fetch-stock-fw.sh                   # REGION=XEU by default; or give a version
#   → repack/stockfw/ (zip, ~4 GB, reused), repack/boot.img, firmware/wifi/wifi/
sh scripts/repack.sh repack/boot.img
```

`fetch-stock-fw.sh` downloads the package with samloader, takes the
`AP_*.tar.md5` out of the zip and runs `scripts/extract-stock-fw.sh` on it
(also usable alone, with an AP file from elsewhere). Existing
`repack/boot.img` and `firmware/wifi/wifi/` are skipped, never overwritten.
The AP part is the same build for all European CSC regions (XEU, ITV, DBT,
...). `extract-stock-fw.sh` checks the md5 trailer, unpacks `boot.img(.lz4)` and
`system.img(.lz4)` (sparse → raw with `simg2img`), and reads the Wi-Fi
directory out of the image with `debugfs` (no root, no mount). It needs
about 5 GB free in `out/`. Use a firmware for **SM-G950F**, ideally the
build that matches the bootloader on the phone, or the latest one. The
boot.img is only a template and is never flashed as-is, so the
bootloader's anti-downgrade check does not apply to it.

**The Wi-Fi CID is not in the package.** `/data/vendor/conn/.cid.info` is
written by Android from the module itself. Use the recorded value if you
have it (this phone: `semco_sem_r02j_e32_b0`). Otherwise pick an nvram
by hand and try it (the matching `bcmdhd_sta.bin_<chiprev>` is taken from
its suffix):

```sh
NVRAM=nvram.txt_r02j_b0 sh scripts/make-ufs-image.sh       # step 6
```

A wrong nvram can load without errors but give a weak or no signal, so
check scan results and signal levels, and try the next one if needed.

### 6. Install Debian on the internal UFS (erases Android's data)

Debian lives on the **USERDATA** partition (sda24, ~58 GB). Installing it
erases Android's apps and data; nothing else on UFS is written. No SD card
and no script on the phone are needed. First build the image (no root
needed):

```sh
CID=semco_sem_r02j_e32_b0 sh scripts/make-ufs-image.sh   # or NVRAM=..., see step 5
#   → out/userdata.img          sparse ext4 image   (routes A, B)
#   → out/debian-ufs-rootfs.tar the same tree, tar  (route C)
```

The script adds what differs from the SD root: fstab by
`PARTLABEL=USERDATA`, the `/etc/s8-ufs-root` marker that the initramfs
requires, the Wi-Fi firmware, and `s8-growfs.service`, which grows the
filesystem from the image size (`SIZE=4G` by default) to the whole
partition on first boot.

#### Route A: TWRP + adb, image written in checked chunks (tested)

> **Status: tested 2026-12-08** on a second SM-G950F (bootloader
> G950FXXUCDVG4, broken screen, TWRP, no SD card), from WSL2 with the
> Windows `adb.exe`. No TWRP menus are needed, so it works without a screen.

```sh
# phone in TWRP (Vol Up + Bixby + Power), adb lists it as "recovery"
BOOT=out/new-boot.img sh scripts/twrp-write-userdata.sh
#   from WSL: ADB=/mnt/c/Users/<you>/AppData/Local/Android/Sdk/platform-tools/adb.exe
adb reboot
```

The script finds USERDATA and BOOT by partition name, unmounts `/data`,
converts the image to raw (`out/userdata-raw.img`, 4 GiB) and writes it in
256 MiB chunks: `adb push` to TWRP's `/tmp` (RAM), `dd` into place,
sha256 read back on the phone. About 19 s per chunk, 5 min in all. If the
connection drops it prints the chunk to resume from
(`sh scripts/twrp-write-userdata.sh <n>`).

Two things that failed on the way, and why the script avoids them:

- **WSL2 + usbipd** drops long transfers (`vhci_hcd: urb->status -104`,
  `connection closed`); afterwards adb moved about 90 KiB/s. The Windows
  `adb.exe` (Android SDK platform-tools) has no such problem: unbind the
  phone from usbipd first (`usbipd detach` + `usbipd unbind`, as
  Administrator).
- **`adb exec-in 'dd of=...'`** loses the end of the stream with TWRP's
  adbd (64 MiB sent, 135 KiB missing, no error). `adb push` is checked
  by adb itself.

#### Route B: Download mode (samloader, heimdall, Odin): failed for USERDATA

> **Status: failed 2026-12-08** on the second phone (G950FXXUCDVG4). Flashing
> **BOOT alone works** (Odin: PASS); USERDATA did not:
>
> - samloader and heimdall over WSL2/usbipd: the handshake passes, then the
>   phone never answers (`Failed to receive PIT file size`, `Failed to
>   receive session total bytes response`). Every failure leaves Download
>   mode hung until a forced restart (Vol Down + Bixby + Power ~10 s).
>   Probably usbipd again (see route A); not tried from native Linux.
> - Odin 3.14 on Windows, `AP_debian.tar`: `boot.img` written, then
>   `userdata.img` **FAIL**. After a failed flash the bootloader starts
>   nothing but Download mode (not even TWRP) until a flash succeeds: an AP
>   tar with only `boot.img` (`tar -H ustar -cf AP_boot.tar boot.img`)
>   passed and cleared it.

```sh
# phone off, then Vol Down + Bixby + Power, Vol Up to continue
samloader flash -p BOOT out/new-boot.img                 # BOOT only
# heimdall flash --BOOT out/new-boot.img                 # same, with heimdall
```

`ODIN=1 sh scripts/make-ufs-image.sh` still writes `out/AP_debian.tar`
(`boot.img` + `userdata.img`) for Odin's AP slot, should another firmware
take the image. Download mode needs OEM unlock on, the same condition as
for flashing TWRP.

#### Route C: TWRP, unpack the tar (untested)

```sh
# TWRP: Wipe → Format Data → type "yes"   (new ext4 on USERDATA)
# TWRP: Mount → Data
adb push out/debian-ufs-rootfs.tar /data/
adb shell 'cd /data && rm -rf media && tar -xpf debian-ufs-rootfs.tar && rm debian-ufs-rootfs.tar && sync'
```

Then flash `out/new-boot.img` (step 7) and reboot. TWRP's tar is untested
with this tarball: if `ls -l /data/usr/bin/sudo /data/lib` in TWRP looks
wrong (owner not root, `/data/lib` not a symlink to `usr/lib`), use route A
or the SD route (step 8).

#### After the first boot

```sh
sh scripts/backup-ufs-partitions.sh    # on the PC: EFS, PARAM, boot LUs → repack/ufs-backup-<date>/
```

Read-only copies of every small UFS partition, over ssh. Keep them private
(EFS has the IMEI). `findmnt /` shows `/dev/sda24`, and `df -h /` the
whole partition once `s8-growfs` has run.

### 7. Flash only the boot image (kernel updates)

After a kernel rebuild only BOOT changes:

- Download mode: `samloader flash -p BOOT out/new-boot.img` (or
  `heimdall flash --BOOT out/new-boot.img`)
- TWRP: **Install → Install Image → select `new-boot.img` → Boot
  partition**, and reboot.

To go back to Android: flash the official firmware (the zip in
`repack/stockfw/`: `samloader flash -b BL_*.tar.md5 -a AP_*.tar.md5 -c CP_*.tar.md5 -s CSC_*.tar.md5`), or
restore TWRP's **Boot** and **Data** backups. Force restart: Vol Down +
Power for about 10 s. Recovery: Vol Up + Bixby + Power. Download mode:
Vol Down + Bixby + Power.

### 8. SD card (optional: rescue root, or SD-only install)

The initramfs falls back to SD p2 when USERDATA has no Debian with the
marker, and `s8.root=sd` on the command line forces it. Useful as a rescue
system, or to run Debian without touching UFS at all.

Card layout: p1 = 1 GiB FAT32 (label `SD`, holds boot images and
`s8-logs/`), p2 = rest, ext4 (label `debian`, rootfs). With the card reader
attached to the PC (**double-check the device name; this erases it**):

```sh
D=/dev/sdX
sudo wipefs -a $D
printf 'label: dos\n,1GiB,c\n,,83\n' | sudo sfdisk $D
sudo mkfs.vfat -F 32 -n SD ${D}1 && sudo mkfs.ext4 -L debian ${D}2
sudo mount ${D}2 /mnt
sudo tar --numeric-owner -xpf out/debian-rootfs.tar -C /mnt
sudo sh scripts/install-wifi-firmware.sh firmware/wifi/wifi <cid> /mnt
sudo umount /mnt
```

**Moving an SD install to UFS** (the older route, tested 2026-12-06): boot
from the SD card, then

```sh
scp scripts/ufs-install-rootfs.sh scripts/rootfs-files/60-ufs-readonly.rules root@172.16.42.1:/root/
ssh root@172.16.42.1
sh /root/ufs-install-rootfs.sh     # backup → type ERASE USERDATA → mkfs + copy
```

It copies the *running* SD root (with your changes) onto USERDATA, after a
backup of the small partitions to SD p1 `s8-ufs-backup/`; copy that to the
PC before confirming.

## Using it

### USB network (always on)

The phone is `172.16.42.1`. Its DHCP server gives the PC `172.16.42.2`.

- **Windows:** the phone shows up as a UsbNcm network adapter.
- **WSL2 (via usbipd):** the interface is `enx025338000002` and WSL does
  not run DHCP on it, so set the address by hand after each attach:
  ```sh
  sudo ip addr add 172.16.42.2/24 dev enx025338000002
  sudo ip link set enx025338000002 up
  ```

Then `ssh root@172.16.42.1` (Debian; default password `s8debian`, change
it), or `telnet 172.16.42.1` when the phone stays in the initramfs.

If built with `USB_SERIAL=1`, there is also a serial console: a COM port on
Windows, or `/dev/ttyACM0` in WSL (`sudo picocom /dev/ttyACM0`). In
Debian, a udev rule starts `serial-getty@ttyGS0` only when that port
exists.

### Wi-Fi

Credentials are configured on the phone only; the rootfs builder does not
store any. The rootfs ships `wpa_supplicant-wlp1s0.conf` with no networks
(`update_config=1`, `country=IT`), `wpa_supplicant@wlp1s0` enabled and
DHCP on `wlp1s0`, so add networks with the s8-settings applet or:

```sh
wpa_cli -i wlp1s0 scan; wpa_cli -i wlp1s0 scan_results
wpa_cli -i wlp1s0 add_network            # prints the id, e.g. 0
wpa_cli -i wlp1s0 set_network 0 ssid '"MySSID"'
wpa_cli -i wlp1s0 set_network 0 psk '"password"'
wpa_cli -i wlp1s0 enable_network 0; wpa_cli -i wlp1s0 save_config
```

Rootfs images built before 2026-12-09 lack these files; create them by hand
as in `scripts/rootfs-files/` (`wpa_supplicant-wlp1s0.conf` mode 600 in
`/etc/wpa_supplicant/`, `60-wlan.network` in `/etc/systemd/network/`), then
`systemctl enable --now wpa_supplicant@wlp1s0` and
`systemctl restart systemd-networkd`.

### Kiosk (Chromium)

sway starts `s8-kiosk` at login (`/etc/s8/kiosk.conf`, included at the end
of `/etc/s8/sway.conf`): Chromium with `--kiosk`, fullscreen, on the page
set by `URL=` in `/etc/s8-kiosk/credentials` (see "Auto-login" below; no
page is built in, without one it shows a blank page). It waits up to 60 s for DNS, then up to
30 s for the TV (`DP-1`) and opens there, else on the panel. Chromium is
started again if it exits or crashes, and moved to the TV each time. Its
profile is `/var/lib/s8-kiosk/chromium` (the login cookie is kept; no
"restore pages", translate or "save password?" popups: `s8-kiosk` sets
them off in `Default/Preferences` before each start).

Chromium renders on the GPU (GPU rasterization, `--ignore-gpu-blocklist`)
and draws the page correctly. It replaced Firefox ESR on 2026-12-09:
Firefox's GPU renderer (WebRender on Panfrost) draws rounded corners square
and glows as hard-edged boxes, and no Mesa debug flag fixes it (`noafbc`,
`nocrc`, `nofp16`, `linear`), nor WebRender's unoptimized shaders; its
software renderer is correct but slower.

**Frame rate and cores.** The TV runs at 1920×1080 **30 Hz** (`output DP-1
mode` in `kiosk.conf`, overriding the settings applet). Chromium draws once
per display refresh, so 30 Hz is its frame cap (it has no setting of its
own). Chromium runs on **all cores** (`S8_KIOSK_CPUS` in
`/etc/default/s8-kiosk`, e.g. `0,5-7` for the four little A53 cores only).

**Direct scanout.** `s8-kiosk` preloads `/usr/local/lib/s8-gbm-linear.so`
into Chromium: its window buffers are allocated LINEAR instead of
Panfrost's AFBC/tiled layouts, so sway hands them straight to the TV plane
instead of compositing every frame on the GPU (with the DPU sysmmus,
patches 0076–0078). sway's GPU time drops to zero, about 0.1 W docked.
`S8_KIOSK_LINEAR=0` in `/etc/default/s8-kiosk` turns it off.
[TESTPLAN-SCANOUT.md](docs/TESTPLAN-SCANOUT.md).

Measured 2026-12-09 on phone 2 (battery power with the charger held off,
"page fps" = `requestAnimationFrame` rate of the page through DevTools,
the rate at which the page's own scripts and layout get a frame done):

| Kiosk setup | Power | Page fps | Chromium CPU | GPU / memory bus | Hottest big core |
|---|---|---|---|---|---|
| little cores, 30 Hz | 3.9-4.0 W | 2-3 | 230 % | 260 / 633 MHz | 75 °C |
| **all cores, 30 Hz (default)** | 4.35-4.8 W (up to 5.3 W while Grafana loads) | ~28 | 195 % | 280-380 / 750-1240 MHz | 80-87 °C |
| all cores, 60 Hz | 5.7 W | ~50 | 230 % | 538 / 1772 MHz | 85 °C and rising |

On the little cores the page's main thread fills one A53 (profile: Blink
style/layout/paint ~40 %, Grafana's scripts ~35 %, the dashboard page's
~25 %): animations still run at 30 fps on the compositor thread, but
Grafana loads and updates slowly. All cores at 30 Hz keeps the page fluid
for 0.4-0.8 W more; 60 Hz doubles the frames for another ~1.4 W and pushes
the GPU near its top step. Firefox for comparison (little cores, 8 fps):
4.0 W software, 4.4 W on the GPU. Details in HANDOFF-CPU.md §8.5.

**Keyboard caveat:** Chromium 156 segfaults in libxkbcommon
(`xkb_state_update_mask`) when the seat carries the keymap of a virtual
keyboard (the wvkbd on-screen keyboard, `wtype`). `s8-kiosk` sets the
keyboard layout again (`swaymsg input type:keyboard xkb_layout us`) before
each start; using the on-screen keyboard can still crash Chromium, which is
then started again.

**Panel off with the TV:** `s8-panel-auto` (started by sway) turns the
internal panel off while `DP-1` is connected (sway `output DSI-1 power
off` + backlight `bl_power` 4) and on again when the TV goes, or when
sway exits.
Another page or screen: `S8_KIOSK_URL=...` or `S8_KIOSK_OUTPUT=DSI-1` in
`/etc/default/s8-kiosk`. To turn it off, delete the `include
/etc/s8/kiosk.conf` line.

**Auto-login:** `s8-kiosk-login` (also started by sway) watches Chromium's
DevTools endpoint (`--remote-debugging-port=9222`, which listens on
127.0.0.1 only) and, whenever the page is the login page (`/auth/login`),
fills in email and password and submits the form; it tries again at most
every 5 minutes while the login page stays. It does not type with `wtype`
(see the keyboard caveat). Credentials live only on the phone:

```sh
printf 'URL=https://dashboard.example/kiosk\nEMAIL=name@example.com\nPASSWORD=secret\n' > /etc/s8-kiosk/credentials
chmod 600 /etc/s8-kiosk/credentials
```

`URL=` is the kiosk page (`S8_KIOSK_URL` in `/etc/default/s8-kiosk`
overrides it). Without `EMAIL=` and `PASSWORD=` nothing is sent. Any local process can drive the
browser through the DevTools port; on this single-user, root-only device
that adds no new access.

### Screen and buttons

| Input | Action |
|---|---|
| Power, short press | display off / on |
| Power, hold 2 s | power off (see below) |
| Volume up / down | brightness up / down (display on) |
| No input for 5 min | dims at 4:50, display off at 5:00 |

From a shell:

```sh
echo 120 > /sys/class/backlight/panel/brightness   # 0..255, kept across reboots
echo 4 > /sys/class/backlight/panel/bl_power       # display off (0 = on)
systemctl edit s8-displayd                          # change timings, e.g. -i 0 = never blank
```

**Power off while docked:** a charger keeps the PMIC on, so the phone
can't switch itself off. It stays halted with the screen dark instead; it
switches off when unplugged, and a power key press boots it again.

### Battery and LED

```sh
cat /sys/class/power_supply/max77865-battery/capacity     # %
grep . /sys/class/power_supply/max77865-*/* 2>/dev/null    # everything
B=/sys/class/power_supply/max77865-battery
echo 100 > $B/charge_control_end_threshold    # charge to full once
echo 80 > $B/charge_control_end_threshold     # back to the limit (start: 75)
```

The limit stops charging at 80 % and resumes below 75 %; the phone runs
from the charger in between. The boot default is in
`/etc/udev/rules.d/90-s8-charge-limit.rules`.

The same rule raises the charger's input current limit from the
bootloader's 1.0 A to 1.8 A. At 1.0 A the kiosk on the TV used
more than the cable gave and the battery drained while docked. 1.8 A is a
ceiling, not a demand: with a Raspberry Pi USB-C supply behind the HDMI
adapter the battery charges at 0.3–0.7 A.

**Weaker chargers are untested.** On a source that gives less than 1.8 A
(a TV's USB port, 5 V 0.9 A) the charger chip should lower its own draw when
the voltage sags; if it doesn't, the source's overload protection cuts out
and the phone keeps seeing the cable unplug and replug. Before relying on
such a source, test for up to 60 s:

```sh
C=/sys/class/power_supply/max77865-charger
for i in $(seq 10); do sleep 3; echo "online $(cat $C/online) ibat $(cat $B/current_now)"; done
dmesg | grep -iE 's2mm005.*(detached|attached)' | tail   # replug loop = bad
```

`online` must stay 1 with no detach/attach lines. If it flaps, go back to
1.0 A with `echo 1000000 > $C/input_current_limit`. A source under about
1.5 A can't run the kiosk anyway: the battery drains either way.

| LED | Meaning |
|---|---|
| red | charging |
| green | full, or held at the charge limit |
| red, fast blink | on a charger but not charging (fault) |
| red, slow blink | on battery, 15 % or less |

`echo "0 7 15 500 5000" > /run/s8-led; pkill -HUP s8-ledd` shows a custom
colour/blink (R G B currents, on/off ms) until the file is deleted.

### Desktop

```sh
systemctl start s8-desktop       # sway on the panel (replaces the tty1 console)
systemctl stop s8-desktop        # back to the console
S8_RENDERER=pixman s8-desktop    # from a root shell: CPU rendering instead of the GPU
systemctl disable s8-desktop     # boot to the console (enabled by default)
```

The bar at the top has three buttons: **term** opens a terminal (foot), **kbd**
shows or hides the on-screen keyboard (wvkbd), **set** opens the settings
applet. A USB keyboard and mouse work through a hub. Super+Enter opens a
terminal, Super+comma the settings, Super+Shift+q closes a window,
Super+Shift+e exits. The config is `/etc/s8/sway.conf`.

The settings applet (`s8-settings`, Python + GTK3: `python3-gi`,
`gir1.2-gtk-3.0`) has three tabs:

- **Display**: mode, scale and on/off for each output (the panel can't be
  turned off, it carries the touchscreen). Outputs are placed left to right,
  panel first. A change is reverted after 15 s unless you tap Keep. Kept
  settings are saved to `/etc/s8/outputs.conf`, which `sway.conf` includes.
- **Wi-Fi**: scan, join (open, WPA2-PSK, WPA3-SAE), forget, disconnect, via
  `wpa_cli` on `wlp1s0`. wpa_supplicant saves the networks itself; WPA2
  passwords are stored as the derived PSK.
- **Network**: DHCP or static IPv4 plus DNS per interface, written as a
  networkd override `/etc/systemd/network/40-s8-<iface>.network`. Reset
  deletes it. `usb0` (the link to the PC) is not editable.

The unit runs sway as root in a logind session on tty1 (`PAMName=login`), so
`/run/user/0` and the session D-Bus belong to the desktop and ssh logins share
them; seatd hands sway the DRM and input devices. Start apps from ssh:

```sh
export XDG_RUNTIME_DIR=/run/user/0 SWAYSOCK=$(ls /run/user/0/sway-ipc.*.sock)
swaymsg exec "chromium --no-sandbox --ozone-platform=wayland"  # root needs --no-sandbox
WAYLAND_DISPLAY=wayland-1 grim /root/shot.png  # screenshot
```

Only Wayland apps work (no Xwayland installed). Chromium is tested and in
the rootfs build (it replaced Firefox ESR, see "Kiosk (Chromium)"). In
`swaymsg exec`, a comma separates sway commands: put command lines with
commas (`--disable-features=A,B`, `taskset -c 0,5-7`) in a script.

## Known issues and limits

### Wi-Fi quirks

The Wi-Fi works, but the hardware and Samsung's firmware need workarounds:

- **Firmware load timing:** brcmfmac is built in and asks for firmware at
  about 0.7 s, before the rootfs (UFS or SD) is mounted. The first probe fails, with
  a harmless upstream WARN in `brcmf_bus_cancel_reset_work`.
  `brcmfmac-bind.service` binds the device again after `local-fs.target`. A
  kernel-side fix would be firmware in the initramfs, or brcmfmac as a
  module.
- **Tiny PCIe window:** PCIe channel 0 has only 4 MiB of outbound address
  space, config space included. The BCM4361 BARs are placed by PCI fixups
  the way the vendor kernel does it: BAR2 (4 MiB TCM) only partly mapped,
  and BAR0 behind a second, translated window.
- **Firmware variant by module ID:** Samsung ships several firmware/nvram
  pairs. The right one is chosen from the CID in
  `/data/vendor/conn/.cid.info`; this phone has `semco_sem_r02j_e32_b0` →
  `bcmdhd_sta.bin_b0` + `nvram.txt_r02j_b0`.
- **Interrupts and power management:** INTx only (no MSI, like the vendor
  kernel), Gen1 link (Gen2 untested), and no L1 substates, runtime PM or
  OOB host-wake.
- **Log noise:** `WLC_SET_ROAM_TRIGGER error (-52)` (iovar not supported by
  this firmware), and a one-off AER CmpltAbrt at BAR0+0x4c on the first
  firmware load.
- **5 GHz:** not verified yet.

### Other limits

- **microSD:** high speed only, ≈20 MB/s. UHS needs the I/O voltage switched
  3.3 → 1.8 V, which needs an S2MPS17 (Speedy bus) regulator driver.
- **No PMIC driver:** uniLoader enables LDO2/34/35 (SD I/O, touch) and
  LDO6/LDO10 (USB PHY) before Linux starts. Linux sees fixed or dummy
  regulators.
- **Persistent kernel log:** ramoops survives warm reboots, panics and
  watchdog resets (records in `/var/lib/systemd/pstore`, see `s8-crashlog
  status`); a forced restart (Vol Down + Power) is untested. TWRP runs the
  vendor kernel, which doesn't read it. Live: the USB network,
  netconsole (HANDOFF-UFS.md, HANDOFF-DISPLAY.md), or the initramfs
  fallback that writes to SD p1 `s8-logs/`.
- **Command line:** set at build time (`CONFIG_CMDLINE`) and includes
  `clk_ignore_unused`, because some bus clocks on the USB/PCIe paths
  aren't described yet (179 gate clocks are on without a consumer).
  `pd_ignore_unused` is gone since patch 0048.
- **USB:** the gadget (link to the PC) runs at high speed only. As a host,
  USB 3 works at 5 Gbit/s in both plug orientations (also next to DP pin
  D), without the vendor SuperSpeed
  CR-port writes.
- Removing the SD card while Debian runs *from it* (fallback boot) crashes
  userspace. With the UFS root it is safe.

## Internal UFS

Works since 2026-12-06: the embedded UFS 2.1 (Samsung KLUCG4J1ED, 64 GB)
runs at HS-G3 x2 and shows up as `sda` (main GPT, 24 Android partitions:
EFS=sda3, BOOT=sda7, RECOVERY=sda8, SYSTEM=sda17, USERDATA=sda24, …) and
`sdb`/`sdc`/`sdd` (bootloader LUs, write-protected by the device). Details
and the bring-up history: [HANDOFF-UFS.md](docs/HANDOFF-UFS.md).

- **Read-only by policy, except USERDATA.** It holds the bootloader, EFS and
  Android. `/etc/udev/rules.d/60-ufs-readonly.rules` sets every UFS partition
  except USERDATA read-only (never the whole `sda`, which would make sda24
  read-only too). Mount with `-o ro`, no fsck/mkfs/parted, and never let a tool
  "repair" the GPT ("Alternate GPT is invalid" is normal on Samsung).
- **Debian runs from UFS (since 2026-12-06, USERDATA = sda24, ext4 label
  `debian-ufs`).** The initramfs boots the GPT partition named USERDATA if it
  carries `/etc/s8-ufs-root`, otherwise the SD card p2 (`s8.root=sd` on the
  command line forces SD). The SD card can be removed. Installing it: step 6
  (image from `scripts/make-ufs-image.sh`, via Download mode or TWRP), or
  from a running SD install with `scripts/ufs-install-rootfs.sh` (step 8). The udev rule
  (`scripts/rootfs-files/60-ufs-readonly.rules`) keeps every other UFS
  partition read-only. **Don't let TWRP "Format Data" / "Wipe Data"**, and
  don't flash USERDATA again, unless you mean to: that is the Debian root.
- Wi-Fi firmware can now be copied from SYSTEM
  (`mount -o ro /dev/disk/by-partlabel/SYSTEM /mnt`, then `/mnt/vendor/etc/wifi`).
- Command-line knobs from patch 0008 if a board misbehaves:
  `ufs_exynos.max_hs_gear=N`, `ufs_exynos.max_lanes=N`.

## Working rules

- Kernel and uniLoader changes live **only** as files in `patches/` and
  `patches/uniloader/`. Edit in the tree, `git diff > patches/NNNN-name.patch`,
  then `git checkout -- .`.
- New code is written against mainline frameworks. The vendor 4.4 tree is
  only a reference for registers and sequences.
- Proprietary firmware stays local (`firmware/`) and is never committed or
  published.
