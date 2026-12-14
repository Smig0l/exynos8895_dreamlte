# Galaxy S8 (dreamlte) mainline — HDMI over USB-C (goal 3b)

HDMI through a USB-C hub is **DisplayPort alternate mode**: the hub turns a
DP signal into HDMI. Three parts: the S2MM005 Type-C chip enters DP mode
and reports HPD; the USB/DP combo PHY gives lanes to DP; DECON2 + the DP TX
drive the picture as a KMS output (`DP-1`).

## 1. Status (2026-12-12)

**Works** (tested on hardware, both plug orientations unless noted):

| patch | what |
|---|---|
| 0024 phy-exynos5-usbdrd | plug orientation (USB 3 on PHY port 0 or 1), DP lane mux (pin D: 2 DP lanes + USB 3; pin C/E: 4 lanes + USB 2), CR-port override retry |
| 0025 s2mm005 | orientation, DP alt mode entry (Discover → Enter Mode → Status → Configure), pin choice, HPD, re-orientation on a missed unplug |
| 0026 dts | SS lanes from the connector to the PHY |
| 0042 drm exynos8895 | DP output: DECON2 + DPP G1 + DP TX as CRTC 1 (`DP-1`) of the `exynos8895` DRM device, LDO37, AUX/EDID, training, PLL_DPU |
| 0043 s2mm005 | HPD to DRM through `drm_connector_oob_hotplug_event()` |
| 0044 dts | DP output on `display-controller@12860000`, `displayport` phandle in the USB-C connector |
| 0045 drm | 4 lanes, HBR2 modes, retraining on IRQ_HPD, `exynos_dp_link` debugfs; 0043 on `system_percpu_wq` |
| 0046 s2mm005 | data role from the chip: a dock attached at boot enters DP mode; DR_Swap requests |
| 0047 drm | PRIME import without swiotlb (sway direct scanout of Panfrost buffers) |

Tested results: 1360×768@60 (RBR × 2), 1080p60 (HBR × 2), 1080p120 and
3840/4096×2160@30 (HBR2 × 2) on two TVs, 0 underruns; hotplug, unplug /
replug, plug B, runtime mode switches from sway, `retrain` from debugfs.
The kiosk runs the TV at 1080p30 (README "Kiosk").

**Open** (details in section 4): 4 lanes / 4K60 on a real pin C adapter,
plug B at HBR2, IRQ_HPD retraining after a real link loss, a
CMU_DPU1 clock driver, fbcon size when the TV comes after boot, MIF/INT/DISP
QoS for high pixel clocks, boot on a PC cable after 0046, DP power draw.

**Known limits:**

- Pin D (2 lanes, USB 3 stays) carries up to 360 MHz pixel clock at HBR2:
  1440p60 (241.5 MHz), 4K at 24/25/30 Hz (297 MHz), 1080p up to 120 Hz.
  4K60 (533/594 MHz) needs pin C (`s2mm005.dp_4lane=1`), which leaves the
  hub at USB 2 only.
- Scanout buffers must be physically contiguous and below 4 GiB (32-bit
  `IN_BASE_ADDR_Y`); imports that are not are refused (patch 0047).
- Formats XRGB8888 / ARGB8888, modifier LINEAR only.
- CMA for scanout must sit in 0x80000000-0xBC800000 or
  0xC0000000-0xFFFFFFFF (32-bit addresses).
- Partner identity reads `0000:0000` when the dock was attached at boot
  (Discover Identity happened under the bootloader); cosmetic.

## 2. How it works

### 2.1 Type-C: DP alt mode entry (S2MM005, patches 0025, 0043, 0046)

- Orientation comes from FUNC_STATE (the CC field that reads 2; the used CC
  always reads 2), applied before the USB role. As sink: charger `cc 4/2` /
  `2/4`, hub with charger `2/1`.
- The data role at attach comes from FUNC_STATE IS_DFP (0046), not from
  the power role: a hub can swap the data role under the bootloader, so the
  chip is already DFP at boot (`dfp 1` in every PD state line).
- VDM IRQ (status word 0x44; 0x0c for the Discover SVIDs/Modes the hub sends
  when it swapped before): Discover ID/SVIDs/Modes logged, `03 32` after
  Discover Modes, pin select `03 30 <pin>` on the first Status
  Update/Attention: D/B/F if the partner prefers multi-function, else
  C/E/A first; `s2mm005.dp_4lane=1` prefers 4 lanes. The PHY mux is set on
  DP Configure; HPD is logged and sent to DRM.
- DP port altmode + partner altmode in sysfs (`port0.0`, svid ff01; partner
  altmode under `port0-partner` while attached). DR_Swap from the partner is
  ignored in DP mode. `03 31` is resent if AP_REQ says alt mode is off
  (Samsung sends `03 31` from the USB manager once its notifier chain is
  ready).
- As real UFP with a UFP_D partner, the driver sends DR_Swap (`03 11`) once
  per attach. typec `dr_set` works (`echo host >
  /sys/class/typec/port0/data_role`), refused while DP is entered.
- The S2MM005 does not always interrupt on unplug; a replug then shows up
  as a power role change (21 → 3). The driver re-applies the orientation if
  the CC lines change while attached (`orientation changed without a
  detach`).
- HPD to DRM (0043): `drm_connector_oob_hotplug_event()` on the node from
  the connector's `displayport` phandle; it waits (500 ms steps, ≤60 s)
  until the display driver is bound. IRQ_HPD is sent as a repeated
  "connected". Queued on `system_percpu_wq`.
- Vendor HPD comes only from the CCIC (VDM Status/Attention). gpa3-1 func 3
  (`dp_irq`) may be a hardware HPD input; it is unused. The TX can force
  HPD with `DP_System_Control_HPD` 0x608 bits 4+5 *(inferred; `DP_HPD=1` in
  dptool)*. Risk "hardware HPD vs AUX" did not show: the driver uses
  only the CCIC HPD and AUX works (whether dptool runs needed `DP_HPD=1` is
  not recorded).
- Timing: plug-in to DP Configure about 0.7 s; boot docked: DP Configure at
  2.4 s. A TV's HPD high came 29 s (Samsung) and 83 s (LG) after Configure.

### 2.2 Orientation and lane mux (PHY, patches 0024, 0026)

Orientation picks the PIPE3 port: CC1 → port 0, CC2 → port 1; port 1 gets
port 0's clocks + reset (vendor `exynos_cal_ss_enable`; vendor
`used_phy_port = !gpi1-7`). Mux: pin D → the port USB does not use goes to
DP (USB 3 stays); C/E → both ports (U3 root port disabled, USB 2 only). A
DP port is released with the vendor CR-port overrides
(`dp_altmode_set_ss_disable`). Logs: `DisplayPort lanes on PHY port(s)
0x2, USB 3 on port 0` (pin D, plug A); pin C: `port(s) 0x3 ...
(disabled)`; detach releases the lanes (`port(s) 0x0`). Failed CR-port
overrides are retried from a delayed work (50 ms, then every 100 ms, 20 tries): `DisplayPort lanes
released on PHY port N (retry)`. Param
`phy_exynos5_usbdrd.exynos8895_flip_ss_port` swaps the port mapping (not
needed). DT (0026): connector `port@1` → PHY `port`; PHY has
`orientation-switch`, `mode-switch`.

| plug | gpi1-7 | FUNC_STATE cc1/cc2 | USB 3 PHY port | pin D DP lanes (PHY LN) | `Lane_Map` | `sbu_sw_sel` gpe7-5 |
|---|---|---|---|---|---|---|
| A (CC1) | 1 | 2/1 | 0 | port 1 = LN0+LN1, `Phy_Enable` 0xFC | 0,1,2,3 (0xE4) | 0 |
| B (CC2) | 0 | 1/2 | 1 | port 0 = LN2+LN3, driver logs `PHY lanes 0x3` | 3,2,1,0 (0x1b) | 1 |

Port 0 was the only USB 3 port used before 0024. `Phy_Enable` = 0xF0 |
lanes. TX init enables only the 2-lane PHY set (the same PHY lanes for pin
C and D); each training try then sets the PHY lanes (in reset while the
PLL relocks). LN0/1 = combo PHY port 1 was inferred from vendor tables;
the table is now confirmed on hardware for both plugs.

### 2.3 Hardware map

No mainline driver fits: the 8895 DECON/DPP are not register-compatible
with decon5433/decon7, and the DP TX only shares a few link offsets with
analogix_dp. The driver is standalone and uses `drm_dp_helper` (AUX, DPCD,
training), `drm_edid`, GEM DMA helpers + `drm_fbdev_dma`.

| block | where | notes |
|---|---|---|
| DECON2 (`decon_t`) | 0x12A40000, SPI 171-175 (fifo, vsync, frame start, frame done, extra), `pd_dpu1` | hard-wired to DP, no output mux; video mode only, HW trigger |
| window/blender | DECON0's space, 0x12861000 (0x1000 + win×0x30) | shared: the vendor writes DECON2's windows via `decon_write(0, …)`. Panel = window 5 (S-Boot), DP = window 0 in our driver (vendor uses win 3) |
| DPP G1 (vendor channel 3, DMA ch2) | DPP 0x1285n000, IDMA 0x128Bn000, DMA common 0x128B0000; IRQ 184/181; `pd_dpu0` | DP plane: no scaler/CSC. G0 (DMA ch1, 0x128B1000 = vendor `idma_g0`) is the panel's |
| DP TX | 0x11090000 (BLK_FSYS0), SPI 340 | PHY registers inside it at 0x900-0x9A0. The "DP PHY" DT node 0x11090904 is only PMU+0x72C bit 0 (isolation) |
| power domains | `pd_dpu0` PMU 0x16484060/64 (status), `pd_dpu1` 0x16484080/84 (child) | both on after boot; never power `pd_dpu0` down (panel). Same scheme as mainline `samsung,exynos5433-pd` *(inferred)* |
| CMUs | DPU0 0x12800000, DPU1 0x12A00000, FSYS0 0x11000000 | mainline clk-exynos8895 has **no CMU_DPU0/1**; FSYS0 DP_LINK gates exist there and go off as unused unless claimed |
| SysMMU DPU0/1/2 | 0x12900000/0x12910000/0x12920000 | all in bypass, so no IOMMU: the planes scan physical CMA addresses |
| LDO37 `VDD_DP_3P3` | S2MPS17 reg 0x62 | 1.8 V + 25 mV steps, 0xC0 = enable bits; 0xFC = on at 3.3 V (vsel 60), 0x3C = off. Off after boot. Needed for the DP PHY PLL and AUX |
| AUX/SBU switch | gpi1-7 = `dp,usb_con_sel` (orientation), gpe7-5 = `dp,sbu_sw_sel` = !gpi1-7, gpi1-3 = `dp,aux_sw_oe` | `aux_sw_oe` is **active low**: 1 at probe, 0 on DP attach. Powered by LDO37 (vendor `dp,aux_vdd` turns it on before gpi1-3 = 0) |

**Register state after boot** (M0, `scripts/dpu-m0-read.sh`, sway on the
panel):

| block | reads | meaning |
|---|---|---|
| PMU | pd_dpu0 0x16484064 = 0x3000F, pd_dpu1 0x16484084 = 0x3000F, PMU+0x72C = 0 | both DPU domains on; DP PHY isolated (bit 0 = 0) |
| CMU_DPU0 | gates 0x2000-0x2100 all 0x00200000, QCH 0x003F0003 | everything on (CG_VAL), automatic Q-channels |
| DECON0 (0x12860000) | GLOBAL_CONTROL 0x113, SRAM_SHARE 0x30 = 0x01001000 (FLOATING\|FF0), BG 0x200 = 0x0B9005A0 (1440×2960), WIN_EN 0x214 = 0x00100000, CHMAP 0x218 = 0x00500000 | running; only window 5, fed by DECON channel 5 |
| DECON0 win5 | CTRL0 0x102, CTRL1 0, END 0x0B8F059F | WIN_FUNC 1 = PD_FUNC_COPY (no blending, alpha ignored), alpha-mult src 2. Windows 0-4: CTRL0 0x300, off |
| DPU DMA (0x128B0000) | CH_MAP 0x99; ch1: EN 0x4, IN_CON 0x02000000 (format 0 = ARGB8888), SRC/IMG 0x0B9005A0, BASE_Y 0xCC000000; ch2-6 off | panel scans G0 at physical 0xCC000000; G1 free for DP |
| SysMMUs | CTRL 0x4, CFG 0x20000, PT_BASE 0, VERSION 0x70000011 | bypass (CTRL bit 0 = 0), v7.0 |
| CMU_DPU1 | +0x0 0xFFF, PLL_CON0_PLL_DPU (+0x140) 0, MUX BUSD/BUSP_USER (+0x100/+0x120) 0, DIV_DECON2 (+0x1800) 0, gates 0x00200000, QCH 0x003F0003 | PLL_DPU off, DPU1 bus muxes on OSCCLK |
| DECON2 (0x12A40000) | GLOBAL_CONTROL 0x20, DISPIF 0x140 = 7, sizes 0x160/0x164 = 0x10001/1, IRQ 0x40 = 0, SRAM_SHARE 0x30 = 0 | idle at reset values |
| FSYS0 DP_LINK gates | 0x1100202C/0x11002030 = 0x00300000 (manual, on), QCH 0x3008 0x003F0003 | S-Boot leaves them on; the driver claims them (`dp-pclk`, `dp-gtc` in 0044), else they go off once `clk_ignore_unused` is dropped |
| DP TX (0x11090000) | 0x0/0x4/0x8/0x100 = 0, 0x104 = 1, 0x608 = 0, 0x900/0x904 = 0, 0x9A0 = 0x154 | at reset |

FSYS0 DP clocks seen on: PCLK + GTC gates, DPGTC user mux on CMU, CMU_TOP
DPGTC mux 1 / div 3 / gate on.

### 2.4 Programming sequence

Source: vendor `DPU/` = `vendor-kernel/drivers/video/fbdev/exynos/dpu/`,
first done from userspace in `scripts/dptool.c`, then in the driver. Order:
pixel clock → DP video config → `VIDEO_EN` → DECON start (the vendor starts
DECON2 only after a window is configured and the DP stream is up).

1. **Power:** LDO37 on (S2MPS17 0x62 = 0xFC), AUX switch GPIOs (gpe7-5 =
   !gpi1-7, gpi1-3 = 0), PMU+0x72C bit 0 = 1 (isolation off).
2. **DP TX init** (`displayport_reg.c` 1327 `displayport_reg_init`, on every
   HPD high): SW reset 0x100, fixed PHY table, `Phy_Enable` 0xF0 | lanes,
   CMN reset, lane reset, PLL lock (`Phy_Lock_Mon` 0x950 = 0x3 when
   locked), `Function_En_1/2/4`, `Lane_Map`.
3. **AUX** (0x3000+, `displayport_reg.c` 858-1270): `Req_Addr_0` 0x3030 =
   len-1 | cmd | 20-bit addr, 16-byte data buffers at 0x3100/0x3200, kick
   `AUX_OP_EN`; `AUX_Status_0` = 2 means no reply. Maps 1:1 to
   `drm_dp_aux.transfer()`. EDID is I2C over AUX.
4. **Training** (`displayport_drv.c` 164-560): standard DP 1.2 CR/EQ,
   RBR/HBR/HBR2, 1/2/4 lanes; swing/pre-emphasis also go to the PHY lane
   registers.
5. **Pixel clock:** CMU_DPU1 `PLL_CON0_PLL_DPU` 0x140 P/M/S from a 26 MHz
   ref + MUX_SEL, and the DECON2 divider 0x1800 (0 = div 1). 148.5 MHz =
   13/594/3 (0xD/0x252/3, register 0xb2520d13); 85.5 MHz = 13/342/3.
   CMU_DPU1 user muxes BUSD/BUSP (0x100/0x120) bit 4 → CMU_DPU0's CLKCMU_DPU1_BUSD/P (they come
   up on OSCCLK). The DECON2 ACLK/VCLK gates are 0x2020/0x2024; CMU_TOP's
   `CLKCMU_DPU1` source must run.
6. **DP video:** the TX measures timing from the DECON2 stream and computes
   M/N itself, so no timing registers. `VIDEO_EN` = `Video_Control_1` bit 7.
   The DP TX BIST colour bars work without DECON.
7. **DECON2** (`decon_reg.c` `decon_reg_init` 2031, `configure_lcd` 1902,
   `start` 2097): clock gating 0xF0 / CLOCK_CONTROL_0 |= 0x00511000,
   SRAM_SHARE 0x30 = FF1|FF2 (0x110000; DECON0 keeps FLOATING|FF0), RGB IF,
   BG size 0x200/0x204, HW_TRIG_EN 0x70, IRQ enables 0x40/0x44, underrun
   scheme 3 + VCLK free run, `DISPIF_CONTROL` 0x140 (sync polarity written
   inverted), porches 0x150-0x15C, sizes 0x160/0x164, frame FIFO 0 /
   splitter / formatter 0 / DISPIF sizes = w×h, `DATA_PATH_CONTROL_2` =
   0x008.
8. **G1 plane** (`dpp_reg.c` 1488-1577): IDMA IRQ 1, `IN_CON` 0x02002000
   (IC_MAX 64, format 4 = XRGB8888), OUT_CON alpha 0xFF, `SRC_SIZE` (line
   length in pixels: this is the stride), OFFSET, `IMG_SIZE` (visible
   size), `IN_BASE_ADDR_Y` 0x40 (**32-bit**), QoS LUT, gating 0xFF; DPP IRQ
   1, IMG_SIZE; SFR_UPDATE_FORCE on both. The DPU DMA can also map a
   channel to a test pattern (`DPU_DMA_CH_MAP` 0x128B0004) without a buffer.
9. **Window 0** in DECON0's window block (0x12861000): CTRL0 0x102 (copy),
   start/end, pixel count; DECON2 0x214 WIN_EN (bit 4×win), 0x218 chmap = 3
   (G1).
10. **Start:** DECON2 `GLOBAL_CONTROL` EN|EN_F + `SHADOW_REG_UPDATE_REQ`
    0x60 (global + windows), RUN_STATUS in < 1 ms. A page flip = new G1
    address + DECON2 shadow update, latched at vsync; vblank = VSTATUS
    (SPI 172).

Running state seen (dptool, M6): DECON2 `GLOBAL_CONTROL` 0x13, only frame
done + vsync pending (no underflow, no extra/conflict IRQ),
`RESOURCE_OCCUPANCY_INFO_1` G1 field = 2 (owned by DECON2), G1 IDMA frame
done with `CFG_ERR` 0. The panel (DECON0) is not disturbed.

### 2.5 KMS driver (patches 0042, 0045, 0047)

One DRM device `exynos8895` (module `exynos8895_decon`; sources
`exynos8895_kms.c` for both CRTCs and PLL_DPU, `exynos8895_dp.c` for the DP
TX, AUX, training, connector, HPD). It extends the zero-copy panel driver
from patch 0040: CRTC 0 = panel (`DSI-1`, DECON0 + G0, S-Boot's DSIM setup
untouched, flips only repoint G0), CRTC 1 = DECON2 + G1 + window 0
(`DP-1`). DT (0044): extra regs/IRQs/clocks/GPIOs/syscon/ACPM on
`display-controller@12860000`; PMU+0x72C via the PMU syscon.

- **HPD:** s2mm005 HPD high → `hpd_work`: LDO37 on (ACPM `pmic.write_reg`,
  type 1, 0x62, 0xFC), switch, TX init, DPCD (5 tries, 100 ms apart). A
  branch device (the hub's HDMI converter) with sink count 0 counts as
  disconnected. Then `drm_kms_helper_hotplug_event`. HPD low →
  disconnected; TX + LDO37 (0x3C) off once the CRTC is off.
- **Modes:** EDID via `drm_edid_read_ddc`; modes the link cannot carry are
  pruned (2 lanes × HBR2 ≤ 360 MHz).
- **Lanes:** min(`max_lanes`, sink DPCD `MAX_LANE_COUNT`). A UFP_D reports
  the lanes of the configured pin (2 for pin D, 4 for pin C), as mainline DP
  drivers assume. If no rate trains on 4 lanes, it falls back to 2.
- **Link rate:** the lowest of RBR/HBR/HBR2 that fits the mode;
  `min_link_rate` forces a higher one. Retrained on each mode change.
- **PLL_DPU:** P/M/S + DECON2 divider computed for any mode, vendor values
  where they exist, ≤0.5 % error. Written directly (no clock driver).
- **IRQ_HPD:** ack `DEVICE_SERVICE_IRQ_VECTOR`; if lanes are out of CR/EQ/
  lock while streaming → retrain in place (video off, same rate and lanes,
  else a new search, video on; DECON2 keeps running), as the vendor does.
  Failure → connector `link-status` BAD + hotplug, so the compositor redoes
  the modeset.
- **Commit tail** `rpm` (CRTC enables before plane updates), so DECON2
  starts with its plane set up.
- **Buffers:** GEM DMA dumb buffers from CMA, 32-bit DMA mask (below
  4 GiB), PRIME export. Formats XRGB8888 + ARGB8888, LINEAR. Pitch: any
  multiple of 4 bytes ≥ width × 4 (and ≤ 0xffff pixels), since `SRC_SIZE`
  works as the stride. wlroots allocates its scanout buffers on the DP
  card with GBM (Mesa's dumb-buffer backend) and Panfrost imports and
  renders into them, so G1 scans sway's buffers with zero copy.
- **Vblank:** events and flip completion from VSTATUS (SPI 172); wlroots
  paces frames on them (without vblank IRQs it would fall back to timers).
- **PRIME import (0047):** imported buffers are mapped for a faux "import"
  device with a 64-bit mask (not DMA-coherent, like the DPU) and refused at
  debug level unless contiguous and below 4 GiB. Own CMA buffers still come
  from the 32-bit device; same-device imports unchanged.
- **Module params** (`/sys/module/exynos8895_decon/parameters/`):
  `max_lanes` (1/2/4, default 4), `max_link_rate` (kHz, default 540000),
  `min_link_rate` (kHz, 0 = lowest that fits), `dp` (default 1; 0 = no DP
  output), `irqs`, `enable` (panel, see HANDOFF-DISPLAY).
- **debugfs** `/sys/kernel/debug/dri/1/DP-1/exynos_dp_link`: link, PHY,
  TX-measured timing, sink lane status, DECON2 underruns. Write `retrain`,
  or `drop` (PHY lanes in reset 50 ms, to make the sink lose the link and
  raise IRQ_HPD). `edid_override` in the same directory.

Probe defers twice (ACPM/GPIO); harmless. Panel takeover at boot 2.15 s,
unchanged. The gpiolib (gpio-keys shared line) and brcmf workqueue WARNINGs
in dmesg are older and unrelated. Boot log: `DECON2 ctrl ...
DisplayPort output on` and `panel scanout taken over from S-Boot,
DisplayPort ready`. On hotplug: `TX on: plug A ...`, `DPCD 1.2, max 540000
kHz x 2 lanes, downstream port yes, sink count 1`, `DP-1 connected`, then
`link trained`, `DP-1: 1920x1080@60, pixel clock 148500 kHz (P 13 M 594 S 3
div 1)`.

### 2.6 Desktop side: sway and the panel

Display output (KMS) and rendering are separate: a Wayland compositor needs
KMS, not a GPU. sway renders on the Mali-G71 (Panfrost, HANDOFF-GPU.md) and
the DP card only scans the result out. The pixman path
(`S8_RENDERER=pixman s8-desktop`) is the fallback if the GPU-to-DP import
breaks. sway (wlroots) was chosen over GNOME/KDE, which assume a fast GPU
and are heavy for 4 GB.

- `s8-desktop` leaves `WLR_DRM_DEVICES` unset, so wlroots opens every KMS
  device and skips panfrost's card (no connectors). wlroots handles
  connector hotplug on a card it already has open.
- `/etc/s8/sway.conf`: `output DP-1 scale 1 position 480,0` (right of the
  panel, which is 480 logical pixels wide at scale 3); the touchscreen
  stays on the panel (`map_to_output Unknown-1`).
- DP-1 comes up as a second desktop (workspace 2).
- sway picks the TV's preferred mode by itself (1360×768 on the Samsung,
  4096×2160@30 on the LG) and restores the mode after a replug. Change it
  with `swaymsg output DP-1 mode 1920x1080@60Hz`.
- No Mesa change is needed. Mesa's kmsro only matters for EGL clients on
  the KMS card itself (`kmscube`, Xorg glamor), and only if the driver is
  not named `exynos`.
- Kiosk: TV at 1080p30, panel off while `DP-1` is connected
  (`s8-panel-auto`), see README "Kiosk".

## 3. Dead ends and lessons

- **AUX timeouts and no PHY PLL lock** (first dptool runs): `Phy_Lock_Mon`
  0x950 = 0, `Cmn_Debug_Mon` 0x954 = 8, `AUX_Status_0` = 2 (no reply) for
  every combination of gpe7-5 = 0/1 × `AUX_PN_INV` 0/1. Cause: LDO37
  `VDD_DP_3P3` was off (0x00 after boot; no Linux driver turns it on and
  S-Boot leaves it off). With 0x62 = 0xFC, PLL locks (0x3) and AUX works:
  LDO37 feeds the DP PHY, not only the AUX switch.
- **swiotlb** (before 0047): sway's direct-scanout tries on fullscreen
  clients (Firefox on the 4K TV) imported Panfrost buffers (shmem pages
  anywhere in RAM) into the 32-bit DECON device. They went through
  swiotlb, which cannot bounce a framebuffer: `swiotlb buffer is full (sz:
  2097152 bytes)` about twice a second, and sway composited anyway.
- **Dock attached at boot, DP stayed off** (before 0046): the hub had
  swapped the data role under the bootloader, so the chip was already DFP,
  but the driver took the data role from the power role (sink → device)
  and ignored the hub's Discover SVIDs/Modes (`VDM irq 0x0c`) as UFP. A
  first fix that sent DR_Swap as UFP went nowhere (it would mean "become
  device").
- **CR-port timeouts in a powered hub** (before the 0024 retry): phone into
  a powered hub, plug B: sink → DR_Swap → host → DP pin D. DP Configure
  came during the dwc3 role switch and all 7 CR-port writes on port 0 timed
  out (DP lanes not released by the USB 3 PHY). With the retry: port 1
  released after 56 ms (plug A), port 0 likewise (plug B).
- **Missed unplug IRQ:** see 2.1 (power role 21 → 3 on replug).
- **Hub without a monitor** reports a branch device with sink count 0: that
  is "disconnected", not an error.
- **`drop` does not provoke IRQ_HPD** through the hub: lanes in reset for
  50 ms, the sink re-locked by itself (lane status ok, no IRQ_HPD), so no
  retrain was needed. If a real loss never raises IRQ_HPD through the
  converter, consider polling lane status.
- **Risks from the plan that turned out fine:** writing DECON2's windows in
  DECON0's shared block and SRAM_SHARE (FF1|FF2 for DECON2) do not disturb
  the panel; the inferred lane map is right for both plugs; sysmmus stay in
  bypass, so no IOMMU; 1080p60 and 4K30 run with 0 underruns at the bus
  rates the system sets; replug ordering against the CR overrides works.
- `build-all.sh`: a patch that fails to apply now stops the build (before,
  `git apply && echo` passed under `set -e` and the unapply step then left
  `linux/` patched).

## 4. Open items

- **4 lanes / 4K60:** untested with a TV. The LG test notes call it "not
  testable with this hub, needs a pin C adapter", although the Anker hub
  does enter pin C with `dp_4lane=1` (USB 2 only); why it was not tried
  with the TV is not recorded. Test: `echo 1 >
  /sys/module/s2mm005/parameters/dp_4lane`, replug: pin C,
  `exynos_dp_link` sink max 4 lanes, `link trained ... x 4`; then 4K60
  with the test EDID (HBR2 × 4). Hub at USB 2 only. Set back to 0. Also
  plug B.
- **Plug B at HBR2 / with the LG TV:** not tested (plug B at HBR × 2 on
  the Samsung TV works).
- **IRQ_HPD retrain** is not exercised by a real link loss yet (see 3).
- **1440p:** only through the test EDID (the LG offers no 1440p mode). Expect
  HBR2 × 2, TX measuring 1481/1440 lines.
- **CMU_DPU1 clock driver** instead of the direct PLL_DPU / mux / divider
  writes (PLL_DPU, `MUX_CLKCMU_DPU1_BUSD/BUSP_USER`,
  `DIV_CLKCMU_DPU1_DECON2`, gates 0x2020/0x2024, CMU_TOP `CLKCMU_DPU1`).
- **fbdev/fbcon size** when the TV comes after boot (console on the TV,
  `con2fbmap`).
- **MIF/INT/DISP QoS:** without the vendor's DVFS votes the bus rates stay
  where the system sets them. The vendor raises them above 148.5 MHz and
  much more for ≥533 MHz; watch the underrun counter at 4K60.
- **0046 regression check:** boot with the phone directly on a PC (should
  stay device, NCM/ssh over 172.16.42.1, no DR_Swap request:
  `attached as sink/device`).
- **DP power draw** (section 5.5).
- Panel: the same DECON/DPP code already serves the panel CRTC (0040);
  nothing open there for DP.

## 5. Reference

### 5.1 Tools

`scripts/dpu-m0-read.sh` (on the phone, read-only, `busybox devmem`): dumps
PMU domains, CMU_DPU0/1, DECON0/2, DPU DMA, sysmmus, FSYS0 gates and the DP
TX. It reads a block only if its power domain is on and its clock gate is
not off, because reading an unclocked block hangs the bus.

`scripts/dptool.c` (static, `/usr/local/sbin/dptool` on the phone): the
whole vendor sequence from `/dev/mem`, without the kernel driver. Needs the
hub in DP mode (s2mm005 "DP Configure"). It predates patch 0042; with the
KMS driver's DP output active both write the same registers, so boot with
`exynos8895_decon.dp=0` to use it *(inferred, not tried)*.

```sh
dptool status                 # read-only register dump
dptool init                   # AUX switch, isolation off, TX/PHY init
dptool dpcd                   # init + DPCD caps + sink status
dptool edid                   # init + EDID (hex)
dptool train [rate] [lanes]   # init + training (rate 6/a/14)
dptool bist [secs] [mode]     # init + train + DP BIST colour bars
dptool scan [secs] [mode]     # DECON2 + G1 scan out the panel's G0 buffer
dptool off                    # video off, PHY off, isolation on
```

Env: `DP_SWSEL` (default from gpi1-7), `DP_SBU`, `DP_OE`, `DP_AUXINV`,
`DP_LANES` (1/2/4), `DP_RATE` (6/a/14), `DP_HPD=1` (force HPD in the TX).
`dptool scan 15 0` showed the panel's sway buffer (1440 wide) as a
1440×1080 window centred in 1920×1080; the TX measured 2200×1125 /
1920×1080. dptool needs LDO37 on: with the debug patch
`patches/debug/0042-DEBUG-acpm-debugfs-pmic-rw.patch` (debugfs PMIC
read/write, LDO control registers only; `EXTRA_PATCHES=...` of
`build-all.sh`):

```sh
echo "1 62" > /sys/kernel/debug/exynos-acpm/pmic; cat /sys/kernel/debug/exynos-acpm/pmic   # read LDO37
echo "1 62 fc" > /sys/kernel/debug/exynos-acpm/pmic                                       # on, 3.3 V
```

### 5.2 Debug commands

```sh
dmesg | grep -iE 's2mm005|usbdrd|dwc3|xhci|usb [0-9]'   # alt mode, PHY, USB
dmesg | grep -iE 'exynos8895|DECON2|DP'                 # KMS driver
cat /sys/kernel/debug/s2mm005                           # PD state, DP line
# no "VDM irq" at all: compare ap_req in the "alternate mode not enabled" line
lsusb -t                                                # 5000M = USB 3 next to DP
ls /sys/class/typec/port0/                              # port0.0 (ff01), orientation
cat /sys/class/drm/card1-DP-1/status /sys/class/drm/card1-DP-1/modes
cat /sys/kernel/debug/dri/1/DP-1/exynos_dp_link
echo retrain > /sys/kernel/debug/dri/1/DP-1/exynos_dp_link   # or: drop
modetest -M exynos8895 -c
modetest -M exynos8895 -s <DP conn>@<crtc 1>:1920x1080 -v
grep -E 'dp-vstatus|DECON' /proc/interrupts             # ~60/s at 60 Hz (SPI 172)
echo 540000 > /sys/module/exynos8895_decon/parameters/min_link_rate   # force HBR2
echo 1 > /sys/module/s2mm005/parameters/dp_4lane         # pin C, replug
```

Expected log lines on a good plug-in (regression check): s2mm005
`orientation normal (CC1)` / `orientation reverse (CC2)`, `VDM irq`,
`partner xxxx:xxxx`, `SVIDs ff01 ...: DisplayPort`, `DP: partner UFP_D ...
pins 0x..`, `Enter Mode ff01: ACK`, `DP Status Update: ... HPD low`, `DP:
pin assignment D`, `DP Configure`, then PHY `DisplayPort lanes on PHY
port(s) ...`; with a TV `DP Attention ... HPD high`, `DP: HPD high to the
display driver`, then the driver lines in 2.5. Retrain: `retrained
(debugfs)` or `retrained (link lost)`. sway: `systemctl restart
s8-desktop`.

Test EDID for modes a TV does not list (`/root/m8-test.edid` on the phone,
from `mkedid.py`: DTDs 4K60 594 MHz, 4K30 297 MHz, 1440p60 CVT-RB 241.5 MHz,
std 1080p60):

```sh
cat /root/m8-test.edid > /sys/kernel/debug/dri/1/DP-1/edid_override
echo detect > /sys/class/drm/card1-DP-1/status
echo reset > /sys/kernel/debug/dri/1/DP-1/edid_override   # remove
```

The TV may show "not supported"; check our side: training, TX-measured
totals (e.g. 1481/1440 for 1440p, 2250/2160 for 4K), vblank rate, no
underruns.

### 5.3 Vendor sources

- `vendor-kernel/drivers/ccic/ccic_alternate.c`: VDM flow, pin choice
- `vendor-kernel/drivers/phy/phy-samsung-usb3-cal.c`: `dp_altmode_*`,
  `exynos_cal_ss_enable`, `exynos_cal_ss_power_down`
- `vendor-kernel/drivers/phy/phy-exynos-usbdrd.c`: `used_phy_port =
  !gpi1-7`, USB_DP notifier
- `vendor-kernel/drivers/video/fbdev/exynos/dpu/`: `displayport_reg.c`,
  `displayport_drv.c`, `decon_reg.c`, `dpp_reg.c`, `regs-decon.h`,
  `regs-dpp.h`, `decon_*.c`, `dpp_*.c`
- DT (`vendor-kernel/arch/arm64/boot/dts/exynos/`): displayport@11090000,
  DP PHY at 0x11090904, `dp,aux_sw_oe = gpi1-3`, `dp,sbu_sw_sel = gpe7-5`,
  `dp,usb_con_sel = gpi1-7`, `dp,aux_vdd`

### 5.4 Tested hardware

- **Anker USB-C hub** 291a:83d2 (Genesys inside), USB 3.1 PD, HDMI out, card
  reader. SVID ff01, DP caps VDO 0x00000c05 (UFP_D plug, pins C+D), Status
  0x1a (UFP_D connected, enabled, multi-function; HPD low without a
  monitor). Pin D: hub + card reader at SuperSpeed (usb 2-1, 2-1.1) in both
  orientations. Pin C: high-speed only, keyboard works. With a charger:
  PR_Swap to sink, PD 5 V 2.5 A; USB 2 side re-enumerates, USB 3 and DP
  state stay. Its DP→HDMI converter is a branch device (downstream port
  type 2 = HDMI); DPCD rev 1.2, max HBR2 × 2 on the first contact, later
  DPCD 1.4, max HBR3 (810000 kHz) × 2 lanes; enhanced framing, TPS3.
- **Samsung TV** (EDID `SAM 07d0`, 2 blocks): preferred 1360×768@60 (85.5
  MHz), CEA 1080p modes. HPD high ~29 s after Configure. 1360×768: RBR × 2,
  PLL 13/342/3. 1080p60: HBR × 2, PLL 13/594/3, CR on try 2 (vs 2 pe 0),
  EQ + symbol lock + align on the first try. Plug B: `PHY lanes 0x3, lane
  map 0x1b`, SBU switch 1, HBR × 2 first try, hub + card reader stay at
  5000M (USB 3 on PHY port 1 next to DP). HPD → driver in 6 ms; unplug →
  `DP-1 disconnected` in 53 ms; replug → picture 1.6 s after attach. dptool BIST 1080p60 (`dptool bist 20 0`, colour bars seen): TX
  measured 1125/1080 lines, sink lanes stayed locked.
- **LG TV** ("LG TV SSCR2", via the hub's HDMI, pin D, one orientation):
  HPD 83 s after Configure; trains HBR2 × 2 (vs 2, pe 0); sway starts at 4096×2160@30
  (297 MHz), TX measured 4400×2250, sink lane status `77 00 81`, 0
  underruns. Mode list: 4K at 24/25/30, 1080p up to 120, 4K60 pruned.
  3840×2160@30 → 1920×1080@120 → 4096×2160@30 via swaymsg, each retrained
  at HBR2 × 2, 0 underruns. No 1440p mode.
- **PC cable:** gadget NCM, ssh over 172.16.42.1, both orientations.
- **Boot docked** (0046; hub powered from the PC, no TV): `attached as
  sink/host (data role swapped before)`, `modes for ff01` (0x0c05), Enter
  Mode ACK, pin D, DP Configure at 2.4 s, hub + card reader at
  SuperSpeed, no replug needed.

### 5.5 Power note (2026-12-12)

From HANDOFF-CPU.md §8 (goal K10): docked on the TV at 1080p with the
browser stopped, phone 2 drew **~3.25 W** at ~80 °C; phone 1 on its panel
in the same quiet state draws **1.15 W** at 36 °C. The DP path (DECON2,
the DP PHY and link, its MIF needs) plus leakage at that temperature
probably make most of the difference, and every hard freeze so far
happened docked. To measure when a TV is available: the HANDOFF-CPU.md §8.1 method with
the TV connected and disconnected back to back, then with the DP output
off (`swaymsg output DP-1 power off`). `s8-dock-diag` does this in one
run, and 0061 stops the panel's frames while docked: HANDOFF-CPU.md §8.6.

Measured 2026-12-14 (phone 2, §8.6 there): a live 1080p30 output costs
~1.15 W over an idle one, almost all of it the trained link and powered
PHY, not the pixels. **0079** parks the link whenever nothing streams
(output off in sway, or an adapter without a monitor): PHY, PMU DP PHY
enable, AUX switch and LDO37 off, the connector stays connected with its
DPCD caps and EDID cached (get_modes no longer reads AUX each time), and
`e8895_dp_link_on()` powers up again before training. ~0.93 W saved with
the output off; `exynos8895_decon.park_link=0` restores the old
behaviour. DECON2 / DP clocks are still enabled once at probe and never
gated (small, open).
