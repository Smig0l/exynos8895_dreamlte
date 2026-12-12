# Handoff: Galaxy S8 (dreamlte) mainline — HDMI over USB-C (goal 3b)

HDMI through a USB-C hub is **DisplayPort alternate mode**: the hub turns a
DP signal into HDMI. Three parts:

1. **S2MM005**: let the firmware enter DP mode, choose the pin assignment,
   follow HPD (monitor plugged) — *done, untested*
2. **USB/DP PHY**: USB 3 on the right PHY port for the plug orientation;
   give the DP lanes away (2 lanes + USB 3, or 4 lanes + USB 2) — *done,
   untested*
3. **Display**: DECON + DisplayPort TX as a DRM/KMS driver for the external
   output (link training, EDID, AUX over SBU with the gpi1-3 / gpe7-5
   switch) — *not started*. Then: console on the monitor (con2fbmap), cage +
   Chromium kiosk.

Parts 1 and 2 can be tested without a monitor (the user has none at the
moment): the hub enters DP mode with HPD low.

## What was added (2026-12-07)

| patch | what |
|---|---|
| 0024 phy-exynos5-usbdrd: exynos8895 orientation + DP lanes | per-variant orientation switch and Type-C mode switch. Orientation picks the PIPE3 port (CC1 → port 0, CC2 → port 1; port 1 gets port 0's clocks + reset, vendor `exynos_cal_ss_enable`). Mux: pin D → the port USB does not use goes to DP (USB 3 stays), C/E → both ports (U3 root port disabled, USB 2 only). A DP port is released with the vendor CR-port overrides (`dp_altmode_set_ss_disable`). Param `phy_exynos5_usbdrd.exynos8895_flip_ss_port` swaps the port mapping |
| 0025 usb: typec: s2mm005: orientation + DP alt mode | orientation from FUNC_STATE (the CC field that reads 2) before the USB role. VDM IRQ (status word 0x44): Discover ID/SVIDs/Modes logged, `03 32` after Discover Modes, pin select `03 30 <pin>` on the first Status Update/Attention (D/B/F if the partner prefers multi-function, else C/E/A first; param `s2mm005.dp_4lane`), mux set on DP Configure, HPD logged. DP port altmode + partner altmode in sysfs; DR_Swap ignored in DP mode; `03 31` resent if AP_REQ says alt mode is off |
| 0026 dts: dreamlte: SS lanes to the PHY | connector `port@1` → PHY `port`; PHY gets `orientation-switch`, `mode-switch` |

Orientation facts measured on hardware (hub without charger):

| plug | gpi1-7 | FUNC_STATE cc1/cc2 | USB 3 PHY port (vendor) |
|---|---|---|---|
| A | 1 | 2/1 | 0 (the only one used before) |
| B | 0 | 1/2 | 1 |

As sink: charger `cc 4/2` / `2/4`, hub with charger `2/1`. The used CC
always reads 2.

## Test plan

Image `out/new-boot-dpalt.img` (patches 0001-0026), also on SD p1
(`/mnt/sdlogs/new-boot-dpalt.img`). Flash with TWRP (Install → Image →
Boot); `new-boot-usbc2.img` is the known-good fallback. Use Wi-Fi ssh.

1. **Boot, nothing plugged.** `dmesg | grep -iE 's2mm005|usbdrd'`: no
   errors about the switch/mux; `ls /sys/class/typec/port0/` shows
   `port0.0` (svid ff01) and an `orientation` file.
2. **Hub without charger, plug A.** Expect `orientation normal (CC1)`, then
   `VDM irq`, `partner xxxx:xxxx`, `SVIDs ff01 ...: DisplayPort`, `DP:
   partner UFP_D ... pins 0x..`, `Enter Mode ff01: ACK`, `DP Status
   Update: ... HPD low`, `DP: pin assignment D` (or C), `DP Configure`,
   PHY `DisplayPort lanes on PHY port(s) 0x2, USB 3 on port 0`.
   `lsusb -t`: card reader still at 5000M with pin D. `cat
   /sys/kernel/debug/s2mm005` shows the DP line.
3. **Same, plug B.** `orientation reverse (CC2)`, PHY `USB 3 on PHY port 1`,
   DP lanes on port 0. Check `lsusb -t` for 5000M (first USB 3 test on
   port 1). If USB 3 fails only here: try
   `echo 1 > /sys/module/phy_exynos5_usbdrd/parameters/exynos8895_flip_ss_port`
   and replug.
4. **4 lanes:** `echo 1 > /sys/module/s2mm005/parameters/dp_4lane`, replug:
   pin C, `port(s) 0x3 ... (disabled)`, the card reader comes back at 480M
   (USB 2 only). Set it back to 0.
5. **Hub with charger** (phone sink, hub DR_Swap): roles as before, plus the
   DP messages after the swap.
6. PC cable: gadget/NCM still works in both orientations.

Send back: `dmesg | grep -iE 's2mm005|usbdrd|dwc3|xhci|usb [0-9]'`, `lsusb -t`,
`cat /sys/kernel/debug/s2mm005`.

If no `VDM irq` line ever shows up: the firmware may wait for something
else (Samsung sends `03 31` from the USB manager once its notifier chain is
ready); compare `ap_req` in the "alternate mode not enabled" line.

## Vendor references

- `vendor-kernel/drivers/ccic/ccic_alternate.c` (VDM flow, pin choice)
- `vendor-kernel/drivers/phy/phy-samsung-usb3-cal.c` (`dp_altmode_*`,
  `exynos_cal_ss_enable`, `exynos_cal_ss_power_down`)
- `vendor-kernel/drivers/phy/phy-exynos-usbdrd.c` (`used_phy_port =
  !gpi1-7`, USB_DP notifier)
- `vendor-kernel/drivers/video/fbdev/exynos/dpu/displayport_*.c`,
  `decon_*.c` (part 3). DT: displayport@11090000, DP PHY at 0x11090904,
  `dp,aux_sw_oe = gpi1-3`, `dp,sbu_sw_sel = gpe7-5`, `dp,usb_con_sel =
  gpi1-7`.

## Status update (2026-12-07): test 1 passed

`new-boot-dpalt.img`, hub without charger, both orientations:

| | plug A (CC1) | plug B (CC2) |
|---|---|---|
| partner | 291a:83d2 (Anker, Genesys inside), SVID ff01 | same |
| DP caps | VDO 0x00000c05: UFP_D plug, pins C+D | same |
| Enter Mode | ACK | ACK |
| Status Update | 0x1a: UFP_D connected, enabled, multi-function, HPD low | same |
| pin / Configure | D / ACK | D / ACK |
| PHY | USB 3 port 0, DP lanes port 1 | USB 3 **port 1**, DP lanes port 0 |
| hub | SuperSpeed (usb 2-1, 2-1.1) | SuperSpeed |

USB 3 in the CC2 orientation (port 1) works for the first time. No CR-port
timeouts. Detach releases the DP lanes (`port(s) 0x0`). The sequence
from plug-in to DP Configure takes about 0.7 s. The partner altmode
appears under `port0-partner` while attached.

Still open: 4-lane test (`dp_4lane`), hub with charger (phone sink + DR_Swap),
PC cable regression; with a monitor: HPD high/IRQ, and whether the lane
mapping is right (only part 3 can show a picture).

## Status update 2 (2026-12-07): 4 lanes, hub with charger

| test | result |
|---|---|
| `dp_4lane=1`, plug A | pin C, `port(s) 0x3 ... (disabled)`: hub and card reader come up at high-speed only, keyboard works. OK |
| `dp_4lane=1`, plug B | pin C, lanes 0x3, but nothing enumerated in the 2.6 s before unplug. **Unclear**: retest with a longer wait |
| hub charger plugged in while attached (plug A) | PR_Swap to sink, PD 5 V 2.5 A; USB 2 side re-enumerates, USB 3 stays, DP state kept. OK |
| phone into a powered hub (plug B) | sink → DR_Swap → host → DP pin D, USB 3 on port 1 at SuperSpeed. **But** DP Configure came during the dwc3 role switch and all 7 CR-port writes on port 0 timed out (DP lanes not released by the USB 3 PHY) |
| PC cable | not seen in the log after the hub tests |

Fix in patch 0024: failed CR-port overrides are retried from a delayed
work (50 ms, then every 100 ms, 20 tries) → `out/new-boot-dpalt2.img`
(also on SD p1), not yet tested. Expect `DisplayPort lanes released on
PHY port 0 (retry)` in the powered-hub case.

## Status update 3 (2026-12-07): parts 1 and 2 done

`new-boot-dpalt2.img`, all on hardware:

| test | plug A | plug B |
|---|---|---|
| hub, no charger: DP pin D + USB 3 | OK | OK (USB 3 on PHY port 1) |
| phone into a powered hub (sink → DR_Swap → host → DP) | OK, CR retry released port 1 after 56 ms | OK, retry released port 0 |
| `dp_4lane=1`: pin C, USB 2 only | OK | OK (USB 2 side up ~1.6 s after Configure) |
| hub charger plugged in while attached (PR_Swap) | OK | - |
| PC cable: NCM, ssh over 172.16.42.1 | OK | OK |

Found: the S2MM005 does not always interrupt on unplug; a replug then
shows up as a power role change (21 → 3). Patch 0025 now re-applies the
orientation if the CC lines change while attached
(`orientation changed without a detach`): `out/new-boot-dpalt3.img`,
tested by the user.

Next: part 3 (DECON + DisplayPort TX DRM driver), needs a monitor.

## Plan for part 3 and the desktop (2026-12-07)

### Display output and GPU rendering are separate

| | Job | State |
|---|---|---|
| Display (KMS) | scans a finished image out | internal panel: `simpledrm` on the S-Boot framebuffer (already a KMS device). External: DECON + DP TX, **this part** |
| Rendering | draws the image | Mali-G71 MP20, no driver (`DRM_PANFROST` off). CPU rendering (pixman, llvmpipe) is enough for a desktop at 1080p |

A Wayland compositor needs KMS, not a GPU. The DP driver comes first and the
session renders on the CPU. The GPU is its own goal (README "Next goals" 6).

### Desktop choice

- **sway or labwc with `WLR_RENDERER=pixman`**, plus foot, waybar/sfwbar,
  wvkbd, Firefox or Chromium (both rasterize on the CPU themselves). No
  GNOME/KDE: they assume a GPU (llvmpipe works but is slow) and are heavy for
  4 GB.
- wlroots drives several DRM devices at once: internal panel (simpledrm,
  portrait, touch) and monitor (new DP driver). Idea: monitor = main screen,
  phone = keyboard/touchpad. Mixing two devices with the pixman renderer
  still needs a test; fallback: a monitor-only session.
- The same session can be tried on the internal panel before HDMI works
  (goal 4), once `INPUT_UINPUT` is on.

### Steps

1. **Research, no monitor:** map the vendor DPU (`decon_*`, `dpp_*`,
   `displayport_*`): which DECON and DPP channel drive DP, the DECON→DP path,
   the DP pixel clock source, CMU gates and power domains (and what the
   mainline `clk-exynos8895.c` lacks), whether the DPU sysmmu can stay in
   bypass for CMA buffers, AUX/SBU switch polarity per orientation.
2. **Minimal KMS driver:** 1 CRTC, 1 plane, XRGB8888 dumb buffers, DP
   encoder + connector: AUX over SBU (gpi1-3 / gpe7-5), EDID, link training,
   HPD from the s2mm005 driver (patch 0025) via the DRM bridge/HPD path.
   Register access and clock checks can be tested without a monitor; AUX,
   EDID and training need one.
3. **First picture:** fbcon on the monitor (`con2fbmap` or fbdev emulation on
   the new device), then `modetest`.
4. **Session:** sway/labwc with pixman on both outputs; `s8-displayd` may
   turn the internal panel off while docked.
5. **Later (goal 6):** panfrost + Mesa, see the GPU handoff.

Bandwidth: pin D (2 lanes + USB 3) carries 1080p60 and 1440p60, 4K only at
30 Hz. 4K60 needs `dp_4lane=1` (pin C), which leaves the hub at USB 2.

## Step 1 result: hardware map for the DP KMS driver (2026-12-07)

Read from the vendor sources only, nothing tested. *(inferred)* marks guesses.
`DPU` = `vendor-kernel/drivers/video/fbdev/exynos/dpu/`, `DTS` =
`vendor-kernel/arch/arm64/boot/dts/exynos/`.

**Reuse:** no mainline driver fits. The 8895 DECON/DPP are not
register-compatible with decon5433/decon7, and the DP TX only shares a few
link offsets with analogix_dp. Plan: a small standalone DRM driver using
`drm_dp_helper` (AUX, DPCD, training), `drm_edid`, GEM DMA helpers +
`drm_fbdev_dma`, and `drm_connector_oob_hotplug_event` for HPD.

### Blocks

| block | where | notes |
|---|---|---|
| DECON2 (`decon_t`) | 0x12A40000, SPI 171-175 (fifo, vsync, frame start, frame done, extra), `pd_dpu1` | hard-wired to DP, no output mux; video mode only, HW trigger |
| window/blender | DECON0's space (0x1000 + win×0x30) *(inferred: shared)* | vendor writes DECON2's windows via `decon_write(0, …)`. S-Boot uses win 5 / G0 for the panel; vendor uses win 3 for DP |
| DPP G1 (channel 3) | DPP 0x1285n000, IDMA 0x128Bn000, DMA common 0x128B0000; IRQ 184/181; `pd_dpu0` | chosen plane: no scaler/CSC, not on S-Boot's sysmmu (G0 = channel 5 is the panel's) |
| DP TX | 0x11090000 (BLK_FSYS0), SPI 340 | PHY registers inside it at 0x900-0x9A0; "DP PHY" node 0x11090904 is only PMU+0x72C bit 0 (isolation) |
| power domains | `pd_dpu0` PMU 0x4060/0x4064 (on, panel; never power down), `pd_dpu1` 0x4080/0x4084 (child) | same scheme as mainline `samsung,exynos5433-pd` *(inferred)* |
| CMUs | DPU0 0x12800000, DPU1 0x12A00000, FSYS0 0x11000000 | mainline clk-exynos8895 has **no CMU_DPU0/1**; FSYS0 DP_LINK gates exist but get disabled as unused unless claimed |

### Programming summary

- **DECON2** (`DPU/decon_reg.c` `decon_reg_init` 2031, `configure_lcd`
  1902, `start` 2097): clock gating (0xF0), `SRAM_SHARE_ENABLE` 0x30 = FF1|FF2,
  BG size 0x200/0x204, HW trigger 0x70, IRQ enables 0x40/0x44, `DISPIF_CONTROL`
  0x140 (free-running clock, sync polarity written inverted), porches
  0x150-0x15C, sizes 0x160/0x164 + splitter/FIFO/formatter = w×h,
  `DATA_PATH_CONTROL_2` = 0x008, window enable 0x214 bit 4*win, channel map
  0x218. Start: `GLOBAL_CONTROL` EN|EN_F, `SHADOW_REG_UPDATE_REQ` 0x60, poll
  RUN_STATUS. The vendor starts DECON2 only after a window is configured and
  the DP stream is up.
- **G1 plane** (`DPU/dpp_reg.c` 1488-1577): IDMA `IN_CON` format 4
  (XRGB8888), `SRC_SIZE` = full width in pixels (**no stride register**: pitch
  must be width×4), `IMG_SIZE`, `IN_BASE_ADDR_Y` 0x40 (**32-bit**: buffers
  below 4 GiB). Page flip = new address + DECON2 shadow update, latched at
  vsync; vblank from SPI 172.
- **DP TX init** (`displayport_reg.c` 1327, on every HPD high): PMU isolation
  off, SW reset 0x100, fixed PHY table, `Phy_Enable` 0xF0 | lanes, the
  CMN/PHY reset sequence with PLL lock, `Function_En_1/2/4`, `Lane_Map`.
- **AUX** (0x3000+, `displayport_reg.c` 858-1270): `Req_Addr_0` 0x3030 =
  len-1 | cmd | 20-bit addr, 16-byte data buffers at 0x3100/0x3200, kick
  `AUX_OP_EN`. Maps 1:1 to `drm_dp_aux.transfer()`.
- **Training** (`displayport_drv.c` 164-560): standard DP 1.2 CR/EQ,
  RBR/HBR/HBR2, 1/2/4 lanes; swing/pre-emphasis also go to the PHY lane
  registers.
- **Video:** the TX measures timing from the DECON stream and computes M/N
  itself, so no timing registers. `VIDEO_EN` = `Video_Control_1` bit 7.
- **Pixel clock:** the DP driver writes CMU_DPU1 directly: `PLL_CON0_PLL_DPU`
  0x140 (P/M/S, 26 MHz ref, e.g. 148.5 MHz = 13/594/3) and DECON2 divider
  0x1800. Order: pixel clock → video config → `VIDEO_EN` → DECON start.

### Orientation, lanes, HPD

| | plug A (gpi1-7 = 1) | plug B (gpi1-7 = 0) |
|---|---|---|
| pin D DP lanes (PHY LN) | LN0+LN1 | LN2+LN3 |
| `Lane_Map` (C/D/E/F) | 0,1,2,3 | 3,2,1,0 |
| `sbu_sw_sel` gpe7-5 | 0 | 1 |

LN0/1 = combo PHY port 1 *(inferred)*, which matches our USB 3 on port 0 for
plug A. `aux_sw_oe` gpi1-3 is **active low**: 1 at probe, 0 on DP attach.
Vendor HPD comes only from the CCIC (VDM Status/Attention), so patch 0025's
HPD has to go to DRM (`drm_connector_oob_hotplug_event`). gpa3-1 func 3
(`dp_irq`) may be a hardware HPD input; if AUX needs HPD, force it with
`DP_System_Control_HPD` 0x608 bits 4+5 *(inferred)*.

**Test patterns:** the DP TX BIST colour bars work without DECON. The DPU
DMA can map a channel to a test pattern (`DPU_DMA_CH_MAP` 0x128B0004) without
a buffer. Each block can be checked on its own.

**IOMMU:** vendor maps through the DPU sysmmus. Bypass is very likely, since
S-Boot scans physical 0xCC000000 *(inferred)*. Check CTRL/VERSION at
0x12910000/0x12920000.

### Risks

1. The shared window block: can writing DECON2's windows disturb the panel?
2. `SRAM_SHARE` conflict: if S-Boot gave DECON0 all FIFOs, DECON2 gets a
   resource-conflict IRQ; changing DECON0 under simpledrm is risky.
3. Hardware HPD vs AUX.
4. The lane mapping is inferred from vendor tables.
5. No CMU_DPU1 clock driver; PLL_DPU sequencing.
6. Without ACPM, MIF/bus rates stay at bootloader values. The vendor
   raises them above 148.5 MHz, so 1080p60 may underrun.
7. 32-bit scanout addresses (CMA in 0x80000000-0xBC800000 or
   0xC0000000-0xFFFFFFFF).
8. Ordering against the USB PHY CR overrides (patch 0024) on replug.

### Milestones

| | needs | what |
|---|---|---|
| M0 | phone only | devmem reads: pd_dpu1 status 0x16484084, CMU_DPU1 PLL, DECON0 0x30 and 0x214/0x218, sysmmu CTRL/VERSION, DECON2 `GLOBAL_CONTROL`, DP regs after enabling the FSYS0 gates |
| M1 | phone only | DT nodes + probe-only driver: pd_dpu1 on, isolation off, DP reset, PHY PLL lock |
| M2 | hub, no monitor | AUX switch on Configure, AUX reads end cleanly in timeout/NACK (maybe the hub's branch device answers DPCD) |
| M3 | monitor | HPD → OOB hotplug, DPCD caps, EDID, modes in `modetest` |
| M4 | monitor | link training 2 lanes (pin D), then 4 (pin C) |
| M5 | monitor | **first picture**: DP BIST colour bars |
| M6 | monitor | DECON2 + DMA test pattern, vsync IRQs; then G1 with a CPU-filled CMA buffer |
| M7 | monitor | full KMS: atomic, page flip, fbdev, `con2fbmap`, then sway/labwc |
| M8 | monitor | both orientations, 4 lanes, underruns, a proper CMU_DPU1 clock driver |

## Status update 4 (2026-12-07): the desktop side is ready (GPU G6/G7)

The table under "Display output and GPU rendering are separate" is out of
date: Panfrost now runs (HANDOFF-GPU.md §0), and a sway session renders on
the Mali-G71 into simpledrm on the internal panel (HANDOFF-GPU.md §0.2f,
`s8-desktop`, `systemctl start s8-desktop`). So M7 ("then sway/labwc") only
needs the DP card to show up. The session is already set up for it:

- `s8-desktop` leaves `WLR_DRM_DEVICES` unset, so wlroots opens every KMS
  device and skips panfrost's card, which has no connectors.
- `/etc/s8/sway.conf` has `output DP-1 scale 1 position 480,0` (to the right
  of the panel, which is 480 logical pixels wide at scale 3) and keeps the
  touchscreen on the panel (`map_to_output Unknown-1`).

What the driver must provide for GPU rendering on the monitor:

1. **Dumb buffers with PRIME export** (`drm_gem_dma` helpers +
   `DRM_GEM_DMA_DRIVER_OPS`): contiguous, below 4 GiB (32-bit
   `IN_BASE_ADDR_Y`), pitch = width × 4 (no stride register). wlroots
   allocates scanout buffers on the DP card with GBM (Mesa's dumb-buffer
   backend, as for simpledrm), and Panfrost imports and renders into them.
   Put `dma-ranges`/a 32-bit DMA mask on the device so CMA stays low.
2. **Formats:** XRGB8888 (+ ARGB8888) with modifier LINEAR only. In
   atomic check, reject a framebuffer with pitch ≠ width × 4 (`-EINVAL`), so
   wlroots tries the next option instead of showing a sheared picture.
3. **Connector type DisplayPort**, so the name is `DP-1`. Hotplug through
   `drm_kms_helper_hotplug_event` (OOB HPD from s2mm005). wlroots handles
   connector hotplug on a card it already has open.
4. Vblank events (SPI 172) and page flip completion: wlroots paces frames
   on them. Without vblank IRQs it falls back to timers, which is fine for
   M6 tests but not for M7.
5. No Mesa change is needed for wlroots. Mesa's kmsro only matters for EGL
   clients on the KMS card itself (`kmscube`, Xorg glamor), and only if the
   driver is not named `exynos`.

While waiting for M7, the pixman path (`S8_RENDERER=pixman s8-desktop`) is
the fallback if the GPU-to-DP import turns out to be a problem.

## Decision (2026-12-07): DP driver next, panel later on the same code

The panel stays on simpledrm, which copies every frame on the CPU (about one
core while scrolling, HANDOFF-DISPLAY.md "Limits and next steps"). The user
chose the DP/DECON2 driver over the quick DT fix for simpledrm. Write the
DECON and DPP parts so that DECON0 + DPP G0 (the panel path S-Boot set up)
can use them later: a zero-copy panel CRTC that only repoints the DPP base
address and uses the DECON0 vblank, leaving S-Boot's DSIM/panel setup alone.
Start: milestone M0 (register reads, phone only).

## M0 result (2026-12-07): register reads, phone only

`scripts/dpu-m0-read.sh` (run on the phone, read-only, `busybox devmem`;
it checks each power domain and clock gate before reading a block). Kernel
#42 with sway running on simpledrm. Nothing hung.

| block | reads | meaning |
|---|---|---|
| PMU | pd_dpu0 0x16484064 = 0x3000F, pd_dpu1 0x16484084 = 0x3000F, PMU+0x72C = 0 | both DPU domains **on**; the DP PHY is still **isolated** (bit 0 = 0) |
| CMU_DPU0 | gates 0x2000-0x2100 all 0x00200000, QCH 0x003F0003 | everything on (CG_VAL), automatic Q-channels |
| DECON0 (0x12860000) | GLOBAL_CONTROL 0x113, SRAM_SHARE 0x30 = 0x01001000, BG 0x200 = 0x0B9005A0 (1440×2960), WIN_EN 0x214 = 0x00100000, CHMAP 0x218 = 0x00500000 | running; **only window 5** is on, fed by DECON channel 5 |
| DECON0 win5 | CTRL0 0x102, CTRL1 0, END 0x0B8F059F | **WIN_FUNC 1 = PD_FUNC_COPY** (no blending: alpha ignored), alpha-mult src 2. Windows 0-4: CTRL0 0x300, off |
| DPU DMA (0x128B0000) | CH_MAP 0x99; ch1 (0x128B1000 = vendor `idma_g0`): EN 0x4, IN_CON 0x02000000 (format 0 = ARGB8888), SRC/IMG 0x0B9005A0, **BASE_Y 0xCC000000**; ch2-6 off | the panel scans out of **G0**; G1 (ch2) is free for DP |
| SysMMU DPU0/1/2 (0x12900000/10000/20000) | CTRL 0x4, CFG 0x20000, PT_BASE 0, VERSION 0x70000011 | **all bypassed** (CTRL bit 0 = 0), v7.0: the DP plane can scan physical CMA addresses |
| CMU_DPU1 (0x12A00000) | +0x0 0xFFF, PLL_CON0_PLL_DPU (+0x140) **0**, MUX BUSD/BUSP_USER (+0x100/+0x120) 0, DIV_DECON2 (+0x1800) 0, gates 0x00200000, QCH 0x003F0003 | **PLL_DPU off**, the DPU1 bus muxes on OSCCLK: the driver must set up PLL_DPU, the user muxes and the DECON2 divider |
| DECON2 (0x12A40000) | GLOBAL_CONTROL 0x20, DISPIF 0x140 = 7, sizes 0x160/0x164 = 0x10001/1, IRQ 0x40 = 0, SRAM_SHARE 0x30 = 0 | idle at reset values; readable |
| FSYS0 DP_LINK gates | 0x1100202C/0x11002030 = 0x00300000 (manual, on), QCH 0x3008 0x003F0003 | S-Boot leaves them on. Mainline clk-exynos8895 has these gates: the driver must claim them, or they go off once `clk_ignore_unused` is dropped |
| DP TX (0x11090000) | 0x0/0x4/0x8/0x100 = 0, 0x104 = 1, 0x608 = 0, 0x900/0x904 = 0, 0x9A0 = 0x154 | readable, at reset |

Consequences:

- **Risk 1/2 (shared windows, SRAM_SHARE):** DECON0 SRAM_SHARE = 0x01001000.
  Decode it against `SRAM_SHARE_ENABLE` bits before writing DECON2's 0x30.
  Use window 3 + DPP G1 (ch2) for DP, as the vendor does, and never touch
  window 5 or ch1.
- **Risk 5:** confirmed, PLL_DPU is off. M1 has to add CMU_DPU1 (PLL_DPU,
  `MUX_CLKCMU_DPU1_BUSD/BUSP_USER`, `DIV_CLKCMU_DPU1_DECON2`, the DECON2
  ACLK/VCLK gates 0x2020/0x2024) to clk-exynos8895, plus CMU_TOP's
  `CLKCMU_DPU1` source if it is not running.
- **IOMMU:** none needed while the sysmmus stay in bypass.
- **simpledrm quick fix** (HANDOFF-DISPLAY.md): `format = "x8r8g8b8"` is safe,
  because window 5 copies without blending.

## M1 from userspace (2026-12-08): `dptool`, AUX times out

Monitor: Samsung TV through the Anker hub (HDMI). The alt-mode side works
with a real sink: plug A, pin D, lanes on PHY port 1, and about 29 s after
Configure a `DP Attention ... HPD high` (the TV came up). "No signal" was
expected: nothing drives DECON2/DP TX yet.

`scripts/dptool.c` (static, `/usr/local/sbin/dptool` on the phone) does the
vendor sequence from `/dev/mem`: AUX switch GPIOs (gpi1-7 → dp_sw_sel,
gpe7-5 = !dp_sw_sel, gpi1-3 = 0), PMU+0x72C bit 0, TX SW reset, PHY table,
Phy_Enable 0xFC (pin D, plug A: LN0+LN1), CMN reset, lane reset,
Function_En, Lane_Map 0xE4; then DPCD/EDID/training/BIST colour bars
(`dptool status|init|dpcd|edid|train|bist [secs] [mode]|off`, env
`DP_SWSEL DP_SBU DP_OE DP_AUXINV DP_LANES DP_RATE DP_HPD`).

Result on kernel #47:

| check | result |
|---|---|
| DP TX/PMU writes | fine, nothing hung |
| PHY PLL (`Phy_Lock_Mon` 0x950) | **never locks** (0; `Cmn_Debug_Mon` 0x954 = 8) |
| AUX DPCD read | **AUX_Status_0 = 2 (no reply)** for gpe7-5 = 0/1 × AUX_PN_INV 0/1 |
| FSYS0 DP clocks | PCLK + GTC gates on, DPGTC user mux on CMU, CMU_TOP DPGTC mux 1 / div 3 / gate on |

Suspect: **LDO37 `VDD_DP_3P3`** (S2MPS17 reg 0x62, 1.8 V + 25 mV steps,
3.3 V on = 0xFC). Vendor `dp,aux_vdd` turns it on before gpi1-3 = 0; no
Linux driver turns it on, and S-Boot probably leaves it off. Its consumer is
the AUX/SBU switch; whether it also explains the PLL is open.

Test image `out/new-boot-dp-pmic.img` (md5 814add30…, also on SD p1 as
`/mnt/sdlogs/new-boot-dp-pmic.img`): series 0001-0041 +
`patches/debug/0042-DEBUG-acpm-debugfs-pmic-rw.patch` (debugfs PMIC read +
write, LDO control registers only), built with the new
`EXTRA_PATCHES=...` option of `build-all.sh`. Fallback: `new-boot-panel-kms5.img`.
Next, after booting it:

```sh
echo "1 62" > /sys/kernel/debug/exynos-acpm/pmic; cat /sys/kernel/debug/exynos-acpm/pmic   # LDO37 now
echo "1 62 fc" > /sys/kernel/debug/exynos-acpm/pmic                                       # on, 3.3 V
dptool dpcd; dptool edid; dptool train; dptool bist 20
```

### Result with LDO37 on (kernel #48, 2026-12-08)

LDO37 read **0x00 (off)** after boot. `echo "1 62 fc" > .../pmic` → both
problems gone: **PHY PLL locks** (`Phy_Lock_Mon` 0x3) and **AUX works**.
So `VDD_DP_3P3` is needed for the DP PHY as well, not only the AUX switch.

| step | result |
|---|---|
| DPCD | rev 1.2, max HBR2, 2 lanes, enhanced framing, TPS3, downstream port type 2 (HDMI): the hub's DP→HDMI converter; sink count 1 |
| EDID (I2C over AUX) | Samsung TV `SAM 07d0`, 2 blocks, preferred 1360×768@60 (85.5 MHz), CEA block lists 1080p60 |
| training | HBR × 2 lanes (pin D, plug A), CR on try 2 (vs 2 pe 0), EQ + symbol lock + align on the first try |
| BIST 1080p60 | PLL_DPU 0xb2520d13 locked (148.5 MHz), TX measures 1125/1080 lines, sink lanes still locked |

The kernel driver must therefore enable LDO37 (ACPM `pmic.update_reg`,
type 1, reg 0x62, 0xC0 enable bits, vsel 60 = 3.3 V) before the PHY init,
and turn it off on unplug.

### M5 + M6 done from userspace (2026-12-08)

- **M5:** `dptool bist 20 0`: colour bars on the TV (seen by the user).
- **M6:** `dptool scan 15 0`: DECON2 + DPP G1 scan out the panel's current
  sway buffer (G0 base, 1440 wide) as a 1440×1080 window centred in
  1920×1080. The user saw the mirrored top of the phone screen. Status:
  DECON2 `GLOBAL_CONTROL` 0x13 (running), pending only frame done + vsync
  (no underflow, no extra/conflict IRQ), `RESOURCE_OCCUPANCY_INFO_1` G1 field
  = 2 (owned by DECON2), G1 IDMA frame done with `CFG_ERR` 0, and the DP TX
  measures a 2200×1125 / 1920×1080 stream from DECON2. The panel (DECON0)
  was not disturbed.

What the working sequence needs (all in `scripts/dptool.c`):

1. LDO37 on (S2MPS17 0x62 = 0xFC), AUX switch GPIOs, PMU+0x72C bit 0, DP TX
   init (vendor `displayport_reg_init`), training (2 lanes HBR, vs 2 pe 0).
2. PLL_DPU P/M/S (148.5 MHz = 0xD/0x252/3) + MUX_SEL, DIV_DECON2 0; DP video
   config (no BIST, timing from the stream), `VIDEO_EN`.
3. CMU_DPU1 user muxes BUSD/BUSP (0x100/0x120) bit 4 → CMU_DPU0's
   CLKCMU_DPU1_BUSD/P (they were on OSCCLK).
4. DECON2: sync polarity written inverted into DISPIF_CONTROL, CLOCK_CONTROL_0
   |= 0x00511000, SRAM_SHARE = FF1|FF2 (0x110000; DECON0 keeps
   FLOATING|FF0), RGB IF, BG size, HW_TRIG_EN, IRQ enables, underrun scheme 3
   + VCLK free run, porches, DATA_PATH_CONTROL_2 = 0x008, frame FIFO 0 /
   formatter 0 / DISPIF sizes.
5. G1: IDMA IRQ 1, IN_CON 0x02002000 (IC_MAX 64, XRGB), OUT_CON alpha 0xFF,
   SRC/OFFSET/IMG sizes, base, QoS LUT, gating 0xFF; DPP IRQ 1, IMG_SIZE;
   SFR_UPDATE_FORCE on both.
6. Window 0 registers in **DECON0's** window block (0x12861000), as the vendor
   does: CTRL0 0x102 (copy), start/end, pixel count; DECON2 0x214 WIN_EN,
   0x218 chmap = 3 (G1).
7. DECON2 EN|EN_F + shadow update (global + windows), RUN_STATUS in < 1 ms.

Next: M7, the kernel driver (DP encoder/connector + DECON2 CRTC + G1 plane,
LDO37 via ACPM `pmic.update_reg`, HPD from s2mm005 via OOB hotplug).

## M7: kernel driver, works (2026-12-08)

The panel driver from patch 0040 is now one DRM device (`exynos8895`) with
two CRTCs: CRTC 0 = panel (`DSI-1`, unchanged behaviour), CRTC 1 = DECON2 +
G1 (`DP-1`). The module keeps its name `exynos8895_decon`; sources are
`exynos8895_kms.c` (both CRTCs, PLL_DPU) and `exynos8895_dp.c` (DP TX,
AUX, training, connector, HPD).

| patch | what |
|---|---|
| 0042 drm: exynos8895: add the DisplayPort output | the dptool sequence as KMS: LDO37 via ACPM `pmic.write_reg` (type 1, 0x62, 0xFC/0x3C), AUX switch GPIOs, PMU+0x72C via the PMU syscon, TX init, `drm_dp_aux` (EDID through `drm_edid_read_ddc`), DP 1.2 training at the lowest rate that fits (RBR/HBR/HBR2), PLL_DPU P/M/S + DECON2 divider computed for any mode (vendor values where they exist, ≤0.5 % error), DECON2 init/start, G1 + DPP + window 0, flips via DECON2 shadow update, vblank from VSTATUS (SPI 172). Commit tail `rpm` (CRTC on before planes). Params: `max_lanes` (2), `max_link_rate` (540000), `dp` (1) |
| 0043 usb: typec: s2mm005: report DP HPD to DRM | `drm_connector_oob_hotplug_event()` on the node from the connector's `displayport` phandle; waits (500 ms steps, ≤60 s) until the display driver is bound; IRQ_HPD = repeated "connected" |
| 0044 dts: dreamlte: DP output | extra regs/IRQs/clocks/GPIOs/syscon/ACPM on `display-controller@12860000`; `displayport = <&display>` in the USB-C connector |

HPD flow: s2mm005 HPD high → `hpd_work`: LDO37 on, switch, TX init, DPCD
(5 tries, 100 ms apart). A branch device (the hub's HDMI converter) with
sink count 0 counts as disconnected. Then `drm_kms_helper_hotplug_event`.
HPD low → disconnected; TX + LDO37 off once the CRTC is off.

Image: `out/new-boot-dp-kms.img` (md5 442180008cc8…), series 0001-0044, no
debug patches. Fallback: `new-boot-dp-pmic.img` or `new-boot-panel-kms5.img`.

### Test plan (each step ≤60 s)

1. Boot without the hub: panel as before (`DSI-1`, sway). `dmesg | grep -i
   -E "exynos8895|DECON2|DP"`: expect `DECON2 ctrl ... DisplayPort output on`
   and `panel scanout taken over from S-Boot, DisplayPort ready`.
   `ls /sys/class/drm/` shows `card*-DP-1`, status `disconnected`.
2. Plug the hub + TV: s2mm005 `DP: HPD high to the display driver`, then
   `TX on: plug A ...`, `DPCD 1.2, max 540000 kHz x 2 lanes, downstream port
   yes, sink count 1`, `DP-1 connected`. `cat /sys/class/drm/card*-DP-1/modes`.
3. `modetest -M exynos8895 -c` / `-s <DP conn>@<crtc 1>:1920x1080 -v`:
   expect `link trained`, `DP-1: 1920x1080@60, pixel clock 148500 kHz (P 13
   M 594 S 3 div 1)`, picture on the TV, ~60 fps flips, SPI 172 counting in
   `/proc/interrupts`.
4. sway: `systemctl restart s8-desktop`, DP-1 to the right of the panel.
5. Unplug: `DP-1 disconnected`, sway drops the output, `TX` off (LDO37 off).
   Replug, then plug B.

### M7 result on hardware (kernel #50, `new-boot-dp-kms.img`)

| test | result |
|---|---|
| boot without hub | panel as before (takeover 2.15 s, sway on `DSI-1`); `card1-DP-1` disconnected; DECON2 IRQs registered. Probe deferred twice (ACPM/GPIO), fine. The gpiolib (gpio-keys shared line) and brcmf workqueue WARNINGs are older |
| hub + TV, plug A | HPD → driver in 6 ms; hub now reports DPCD 1.4, max HBR3 × 2 lanes, sink count 1; EDID via DRM (preferred 1360×768, CEA 1080p modes). sway lit DP-1 as a second desktop (workspace 2) at 1360×768@60: **RBR × 2**, vs 2 pe 0, PLL 13/342/3. G1 scans sway's buffer (zero copy), `dp-vstatus` 60/s, no underrun/FIFO/extra IRQ |
| `swaymsg output DP-1 mode 1920x1080@60Hz` | retrained **HBR × 2**, PLL 13/594/3, 60 Hz, clean |
| unplug / replug | `DP-1 disconnected` 53 ms after detach; replug → picture again 1.6 s after attach, sway restores 1080p by itself |
| plug B (flipped) | `PHY lanes 0x3, lane map 0x1b`, SBU switch 1, HBR × 2 first try, picture OK; hub + card reader still at 5000M (USB 3 on PHY port 1 next to DP) |

Open (M8): 4 lanes (pin C, `max_lanes=4` + `s2mm005.dp_4lane=1`), HBR2
modes (1440p), retrain on IRQ_HPD link loss (only logged now), a CMU_DPU1
clock driver instead of the direct PLL_DPU writes, fbdev/fbcon size when
the TV comes after boot, s2mm005 should use `system_percpu_wq`/`dfl_wq`
(dmesg notes the deprecated `system_wq`).

## M8: 4 lanes, HBR2 modes, retraining (2026-12-08)

Patch **0045** (drm: exynos8895: DP 4 lanes, link retraining, link
debugfs), plus 0043 now queues on `system_percpu_wq`.

| item | how |
|---|---|
| lanes | min(`max_lanes`, sink DPCD `MAX_LANE_COUNT`). A UFP_D reports the lanes of the configured pin (2 for pin D, 4 for pin C), as mainline DP drivers assume. `max_lanes` default is now **4**; pin C still needs `s2mm005.dp_4lane=1` + replug. TX init enables only the 2-lane PHY set (same PHY lanes for pin C and D); each training try sets the PHY lanes (in reset while the PLL relocks). No rate trains on 4 lanes → 2 lanes |
| link rate | lowest that fits; `min_link_rate` (kHz) forces a higher one, to test HBR2 with a 1080p sink. Pin D (2 lanes) carries up to 360 MHz at HBR2: 1440p60 (241.5) and 4K30 (297); 4K60 (533/594) needs pin C |
| IRQ_HPD | ack `DEVICE_SERVICE_IRQ_VECTOR`; lanes out of CR/EQ/lock while streaming → retrain in place (video off, same rate and lanes, else a new search, video on; DECON2 keeps running), as the vendor does. Failure → connector `link-status` BAD + hotplug, so the compositor redoes the modeset |
| debugfs | `/sys/kernel/debug/dri/1/DP-1/exynos_dp_link`: link, PHY, TX-measured timing, sink lane status, DECON2 underruns. Write `retrain`, or `drop` (PHY lanes in reset 50 ms: the sink should lose the link and raise IRQ_HPD) |

Not done: a CMU_DPU1 clock driver, fbcon size when the TV comes after boot,
MIF/INT/DISP QoS (the vendor raises them above 148.5 MHz and much more for
≥533 MHz; watch the underrun counter at 4K).

Image `out/new-boot-dp-m8.img` (md5 779e5a85…), series 0001-0045, copied
to `/root/` on the phone. Test EDID (`/root/m8-test.edid`, from
`mkedid.py`: DTDs 4K60 594 MHz, 4K30 297 MHz, 1440p60 CVT-RB 241.5 MHz,
std 1080p60) for modes the TV may not list:
`cat /root/m8-test.edid > /sys/kernel/debug/dri/1/DP-1/edid_override;
echo detect > /sys/class/drm/card1-DP-1/status` (remove: `echo reset >
.../edid_override`). The TV may show "not supported"; the check is our side:
training, TX-measured totals, vblank rate, no underruns.

### Test plan (each step ≤60 s)

1. Boot, hub + TV (plug A): as M7; `cat .../exynos_dp_link`: 2 lanes (pin D).
2. **Retrain:** `echo retrain > .../exynos_dp_link` → `retrained (debugfs)`;
   `echo drop > ...` → s2mm005 Attention with IRQ_HPD → `retrained (link
   lost)`, picture back. If no IRQ_HPD arrives, the sink does not report the
   loss through the converter (then consider polling lane status).
3. **HBR2:** `echo 540000 > /sys/module/exynos8895_decon/parameters/min_link_rate`,
   `swaymsg output DP-1 mode 1360x768@60Hz` then back to 1080p → `link
   trained: 540000 kHz x 2`. Set back to 0.
4. **High modes:** EDID override, `swaymsg output DP-1 mode 2560x1440@60Hz`,
   then `3840x2160@30Hz`: HBR2 x 2, PLL, TX measures 1481/1440 and 2250/2160
   lines, `dp-vstatus` IRQ rate, underruns.
5. **4 lanes:** `echo 1 > /sys/module/s2mm005/parameters/dp_4lane`, replug:
   pin C, `exynos_dp_link` sink max 4 lanes?, `link trained ... x 4`; then
   4K60 with the EDID override (HBR2 x 4). Hub at USB 2 only. Set back to 0.
6. Plug B for steps 1 and 5.

### M8 result so far, and patch 0046 (2026-12-08)

Kernel #52 (`new-boot-dp-m8.img`) boots without a TV: panel and sway as
before, no new warnings, `exynos_dp_link` readable, `max_lanes` 4. A hub
replug enters DP as before (DR_Swap → host, pin D, Configure). The M8 link
code needs HPD high, so it waits for the TV.

Found: booted **with the hub already attached**, DP stays off. Kernel #53
(first try: DR_Swap request as UFP) showed the real cause: the chip is
already **DFP** at boot (`dfp 1` in every PD state line: the hub swapped
under the bootloader), but the driver took the data role from the power
role (sink → device) and ignored the hub's Discover SVIDs/Modes (`VDM irq
0x0c`) as UFP. Our DR_Swap request then went nowhere (it would mean
"become device").

Patch **0046** (usb: typec: s2mm005: data role from the chip, DR_Swap
requests): the data role at attach comes from FUNC_STATE IS_DFP, so the
0x0c VDMs take the DFP path (modes parsed, `03 32` → Enter Mode → DP
Configure, as on a fresh plug). Kept: as real UFP with a UFP_D partner,
send DR_Swap (`03 11`) once per attach; typec `dr_set` (`echo host >
/sys/class/typec/port0/data_role`; refused while DP is entered).

Image `out/new-boot-dp-m8c.img` (#55, md5 b6613f4b…), series 0001-0046,
on SD p1. Tests: boot docked → `attached as sink/host (data role swapped
before)`, `modes for ff01`, Enter Mode, DP Configure, hub on USB.
Boot on the PC cable → `attached as sink/device`, no DR_Swap request,
NCM/ssh over 172.16.42.1.

`build-all.sh`: a patch that fails to apply now stops the build (before,
`git apply && echo` passed under `set -e` and the unapply step then left
linux/ patched).

**0046 result (kernel #55, `new-boot-dp-m8c.img`):** boot docked (hub
powered from the PC, no TV): `attached as sink/host (data role swapped
before)`, SVIDs ff01, modes 0x0c05, Enter Mode ACK, pin D, DP Configure at
2.4 s, hub + card reader at SuperSpeed. No replug needed. Partner shows
0000:0000 (Discover Identity happened under the bootloader); cosmetic.
Still to check: boot with the phone directly on a PC (stays device,
NCM).

**M8 TV test (kernel #55, LG TV "LG TV SSCR2" via the hub's HDMI, pin
D):** HPD at 83 s; DPCD 1.4 reports max 810000 kHz × 2 lanes (the hub
converter offers HBR3 but pin D gives only 2 lanes). The link trains at
**HBR2 × 2** (vs 2, pe 0), and sway comes up at **4096×2160@30** (297 MHz)
on its own. debugfs: TX measured 4400×2250 total, sink lane status `77 00
81` ok, DECON2 underruns 0.
- `retrain` → retrains 1, same rate and lanes, picture back.
- `drop` (lanes in reset for 50 ms) → the sink re-locked by itself: no
  IRQ_HPD, lane status ok, so no retrain was needed. The IRQ_HPD
  retrain path is not yet exercised by a real link loss.
- Mode list (2 lanes × HBR2 ≤ 360 MHz): 4K at 24/25/30, 1080p up to 120,
  4K60 correctly pruned.
- Runtime switches through swaymsg: 3840×2160@30 → 1920×1080@120 →
  4096×2160@30, each retrained at HBR2 × 2 with the measured timing
  correct and 0 underruns.
- Not testable with this hub: 4 lanes / 4K60 (needs a pin C adapter),
  plug B with the TV. 1440p only through the edid_override test EDID
  (the LG offers no 1440p mode).

## Power note (2026-12-12)

From HANDOFF-CPU §0.10-0.11 (goal K10): docked on the TV at 1080p with the
browser stopped, phone 2 drew **~3.25 W** at ~80 °C; phone 1 on its panel
in the same quiet state draws **1.15 W** at 36 °C. The DP path (DECON2,
the DP PHY and link, its MIF needs) plus leakage at that temperature
probably make most of the difference, and every hard freeze so far
happened docked. To measure when a TV is available: the §0.10 method with
the TV connected and disconnected back to back, then with the DP output
off (`swaymsg output DP-1 power off`).
