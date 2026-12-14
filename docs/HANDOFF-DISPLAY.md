# Panel: KMS driver, brightness, display on/off, power key, power off

**Status: works on SM-G950F** (tested docked).

| What | How |
|---|---|
| Scanout | DRM driver `exynos8895` (patches 0040–0041): zero copy on S-Boot's DECON0/DSIM pipeline, vblank from the DECON frame IRQs, connector `DSI-1`, 1440×2960@60. `exynos8895_decon.enable=0` on the cmdline brings simpledrm back |
| Brightness | `/sys/class/backlight/panel/brightness`, 0–255, luminance linear in the value. Saved/restored across boots by `systemd-backlight@backlight:panel` |
| Display off/on | `/sys/class/backlight/panel/bl_power` (4 = off, 0 = on): DCS display off + sleep in / sleep out + display on |
| Power key, short press | display off ↔ on (`s8-displayd`) |
| Power key, 2 s hold | "*** Powering off ***" on tty1, then `systemctl poweroff` |
| Volume up/down | brightness up/down (~20 % steps) while the display is on |
| Idle | dim after 290 s without touch/key input, display off at 300 s |
| `poweroff` | with charger: panel dark, CPUs halted; unplugging switches it off, a power key press boots again. Without charger: expected to switch off (not tested yet) |
| `reboot` | mainline `syscon-reboot` (PMU SWRESET), unchanged |

Pieces: kernel patches 0011–0015 and 0040–0041,
`scripts/rootfs-files/s8-displayd.{c,service}`,
`scripts/rootfs-files/10-s8-powerkey.conf` (logind drop-in). The DisplayPort
output (TV) is in HANDOFF-HDMI.md; it reuses the DECON/DPP code of patch 0040.

## Panel KMS driver (patches 0040, 0041)

Mainline has no DECON/DSIM DRM driver for the 8895, nor an S6E3HA6 panel
driver. S-Boot sets up DECON0 + DSIM for the S6E3HA6 panel (command mode,
TE trigger, DSC 3 slices: `DSIM_RESOL` reads 480×2960) and leaves it
running. The driver keeps that pipeline and only repoints the DMA.

`drivers/gpu/drm/exynos8895/exynos8895_decon.c`, DRM driver `exynos8895`,
DT node `display-controller@12860000` (`samsung,exynos8895-decon-sboot`):

- **Keeps S-Boot's pipeline** (DECON0 command mode, TE trigger, window 5
  PD_FUNC_COPY, DSIM + DSC, panel). It never starts or stops the DECON.
- **Flip** = DPU DMA G0 (`0x128B1000`): `IN_CON` format (4 = XRGB8888,
  0 = ARGB8888), `SRC_SIZE` = height | pitch/4 (any pitch that is a multiple
  of 4), `IMG_SIZE` 1440×2960, `IN_BASE_ADDR_Y` (+0x40) = GEM DMA address,
  then `SHADOW_REG_UPDATE_REQ` |= GLOBAL | WIN5. The hardware latches it at
  the next frame start; no `IDMA_SFR_UPDATE_FORCE` (`IDMA_ENABLE` bit 4) is
  needed (`update_req 0x80000020` right after the write, 0 afterwards).
- **Buffers**: GEM DMA (CMA, 32-bit mask, the DPU sysmmus are in bypass),
  dumb buffers with PRIME, so wlroots/GBM + Panfrost render straight into
  the scanout buffer. `CMA_SIZE_MBYTES` 32 → **256** (17 MB per buffer).
- **Formats**: XRGB8888 and ARGB8888. Window 5 does not blend, so ARGB8888
  carries a "pixel blend mode" property that only offers "None" (this also
  silences DRM's "alpha exposed" warning). ARGB8888 is needed: glmark2 and
  legacy AddFB depth 32 use it (`Failed to create FB: -22` without it).
- **Vblank**: DECON0 frame start + frame done IRQs (SPI 143/144 = GIC hwirq
  175/176, vendor `decon_f` order, ~61 Hz each, one handler that reads
  `INTERRUPT_PENDING`). The flip event is sent only when
  `SHADOW_REG_UPDATE_REQ` reads back 0. A 50 ms timer sends it anyway when
  there are no frames. In practice DECON keeps making frames even with the
  panel asleep (482 IRQs in 4 s with `bl_power` 4), so the timer rarely
  fires.
- **DECON sends frames continuously** (HW trigger by TE, even with
  `TRIG_AUTO_MASK_EN`): data written straight to /dev/fb0 shows up without a
  flip, so fbcon and other direct fbdev writes work.
- **Off** (CRTC/plane disable, poweroff): G0 goes back to S-Boot's buffer
  at 0xcc000000 (`memory-region = <&cont_splash_mem>`), cleared to black.
- **simpledrm** is removed at probe (`aperture_remove_conflicting_devices`).
- **Probe check**: refuses (`-ENODEV`, simpledrm stays) unless DECON0 is
  enabled, BG = 1440×2960 and window 5 is on. It logs what it found, at
  debug level. On this phone: `DECON0 ctrl 0x113 bg 0xb9005a0 win_en
  0x100000 chmap 0x500000 trig 0x1281 irq_en 0x303011; G0 en 0x4 con
  0x2000000 base 0xcc000000`.
- Connector `DSI-1` (simpledrm's was `Unknown-1`), 1440×2960@60, 70×143 mm.
  `s8-sway.conf` configures both names; touch maps to `DSI-1`.
- A second plane (`plane-1`) is exposed, unused so far.

Results (2026-12-07):

| Test | Result |
|---|---|
| Boot | takeover at 0.61 s (simpledrm at 0.47 s); no flip timeouts; CMA 210 of 256 MB free with sway |
| sway + fullscreen vkcube, 10 s | DECON IRQs 1232 (≈61 Hz), sway 18 % CPU, **no kernel copy worker** (≈1 core with simpledrm), G0 flips between CMA buffers |
| vkmark in sway, PanVK (`PANVK_DEBUG=sync`), `fifo` | cube and phong **60.0 FPS** (16.667 ms): vsync pacing from the flip events works |
| same, `mailbox` | cube 298, phong 224 FPS rendered; display stays at 60 Hz |
| panel off/on (`bl_power` 4 → 0) during vkmark `fifo` | stays at 60 FPS, panel comes back, no errors |
| `systemctl stop/start s8-desktop` × 3 | G0 switches sway buffer ↔ fbcon buffer (0xF0100000), no errors, no CMA leak |
| sway `output DSI-1 power off/on` | off → G0 = 0xCC000000 (black), on → back to sway's buffer |
| `glmark2-es2-drm --winsys-options=drm-device=/dev/dri/cardN` (sway stopped) | 1440×2960 fullscreen: build **847**, phong **456**, texture **685** FPS, score 661 (render rate; the panel still shows 60 Hz) |

Quick checks:

```sh
dmesg | grep -i -E "exynos8895-decon|simpledrm|drm"
ls -l /sys/class/drm/card*/device/driver      # one exynos8895-decon, one panfrost
grep -E " (143|144) " /proc/interrupts       # counts rise while flipping
busybox devmem 0x128B1040 32                 # G0 base: a CMA address, not 0xcc000000
```

Binding by hand for debugging (with `exynos8895_decon.enable=0` at boot):

```sh
echo 1 > /sys/module/exynos8895_decon/parameters/enable
# optional: echo 0 > /sys/module/exynos8895_decon/parameters/irqs  (timer only)
echo 12860000.display-controller > /sys/bus/platform/drivers/exynos8895-decon/bind
```

**Lesson from the bring-up (kernel config):** the first two KMS images hung
at uniLoader's "booting kernel" with no log. The driver was not the cause:
a `make olddefconfig` on the *unpatched* tree (to compile-test the driver)
dropped every option the patches add (MFD_MAX77865, PCIE, poweroff,
thermal, backlight, S2MM005, CPUPM), and later builds answered N to them.
Rule: never run Kconfig targets on the bare tree with `linux/out/.config`;
to rebuild the config, delete it and let `build-all.sh` run
`config-dreamlte.sh` with the patches applied (stdin `</dev/null`).

### simpledrm, for comparison (fallback with `enable=0`)

simpledrm copies every frame on the CPU: sway renders on Panfrost into
simpledrm's dumb buffers, then simpledrm copies the damaged area into the
S-Boot framebuffer at 0xcc000000 in its atomic commit (a kworker). While
scrolling the whole screen is damaged: 1440×2960×4 = 17 MB per frame.
Every `/proc/<kworker>/stack` sample during a 60 fps Firefox scroll was in
`drm_sysfb_plane_helper_atomic_update` → `drm_fb_xrgb8888_to_argb8888`
(`_line` + `memcpy_toio`): about **one CPU core**. Two reasons:

- the DT declares the framebuffer as `a8r8g8b8` while wlroots renders
  XRGB8888, so simpledrm converts every pixel instead of `drm_fb_memcpy`;
- the framebuffer node uses `reg`, so simpledrm maps it as I/O memory
  (`devm_ioremap_wc`, `memcpy_toio`). With `memory-region =
  <&cont_splash_mem>` it would use `devm_memremap(MEMREMAP_WC)` and memcpy.

A cheaper simpledrm (not done, superseded by the KMS driver): add
`memory-region = <&cont_splash_mem>` and `format = "x8r8g8b8"` (window 5
does not blend, see above). Roughly half the copy cost; the copy stays.

### Direct scanout of fullscreen clients (2026-12-12): not happening

Goal K9 of HANDOFF-CPU.md §8.3–8.4 (phone 1, Chromium kiosk fullscreen on DSI-1):
sway composites every frame on the GPU (3.2–3.8 s of GPU time per 10 s)
instead of handing Chromium's buffer to the plane.

1. At scale 3 the panel is 480×986.67 logical, so the fullscreen window is
   1440×2958: wlroots logs "Primary buffer size mismatch". Scale 4 (360×740,
   Android's logical size) removes the message, but sway's GPU time stays.
2. The software cursor ("Falling back to software cursor on output DSI-1"):
   hidden (`seat seat0 hide_cursor 100`), no change.
3. **Chromium's buffers are larger than the output**: its ARGB8888 dmabufs
   are 2000×2960, 2080×3328, 2560×3040 … cropped by a viewport
   (WAYLAND_DEBUG; opaque region set, no subsurfaces). The plane scans out a
   whole buffer only, and debugfs `framebuffer` lists only sway's three
   1440×2960 XR24 swapchain buffers: wlroots never tries a Chromium buffer.

To get it: source crop (and pitch) support in the plane (src-x/y/w/h into
the DPP/IDMA), plus an output size the window matches (scale 4, or a
mode/scale that divides evenly).

**Patches 0076-0077 (2026-12-14, tested on phone 2; TESTPLAN-SCANOUT.md).**
Sysmmus translate, panel and DP (up to 4K30) run with 0 underruns, no
faults. With `s8-gbm-linear.so` (Chromium's window buffers LINEAR, preloaded
by s8-kiosk) sway scans Chromium out directly: 0 GPU time for sway, about
0.1 W less docked. 0078 fixes the late-IOMMU-probe WARN
(TESTPLAN-SCANOUT.md).
A fourth blocker was the real one: the DPU read physical addresses (all
three DPU sysmmus in bypass), and Chromium's buffers are Panfrost shmem
pages scattered in RAM, so 0047 refused every import and wlroots fell
back to composition before any size check. Now:

- **SysMMU DPU1** (G0, panel) and **DPU2** (G1, DisplayPort) are
  described (`iommus` on the display node, mainline `exynos-iommu`, v7.0
  non-VM layout) and translate once the display device is runtime-active.
  Every buffer maps contiguously into a 32-bit IOVA space. S-Boot's
  framebuffer (0xcc000000, scanned out at boot and while the panel is off)
  is mapped 1:1 via `iommu-addresses`. Undo: `iommu.passthrough=1`.
- **Source crop in the IDMA** (vendor `dpp_reg_set_size`): `SRC_OFFSET`
  x [12:0] / y [28:16], `SRC_SIZE` = whole buffer (stride in pixels ×
  height), `IMG_SIZE` and `DPP_IMG_SIZE` = shown part, base = buffer start.
  Limits: buffer ≤ 65534 × 8190, offset ≤ 8191, shown 16-4096. Only VGF0/1
  scale, so the cropped size must still equal the output size.
- Not done: the vendor's per-channel TLB prefetch (`sysmmu,tlb_property`,
  PREFETCH_PREDICTION on G0/G1); add it if 4K30 underruns appear. A SysMMU
  fault panics (mainline behaviour); the panic and fault address end up in
  ramoops.
- On the panel the scale-3 size mismatch (point 1) still applies; docked
  (DP-1 at scale 1) it does not.

## Brightness and on/off over the S-Boot DSIM (patches 0011, 0012)

DECON keeps sending frames, and the DSIM accepts SFR packets in between, so
a driver can talk DCS to the panel without touching the pipeline setup.

`drivers/video/backlight/s6e3ha6-sboot-bl.c` (`samsung,s6e3ha6-sboot-backlight`,
reg = DSIM at `0x12870000`):

- **Packet send** (vendor `dsim_write_data`): payload words to
  `DSIM_PAYLOAD` (0x5c), then the header `{bta<<24 | d1<<16 | d0<<8 | type}`
  to `DSIM_PKTHDR` (0x58), then poll `DSIM_FIFOCTRL` (0x68) bit 10
  (`EMPTY_PH_SFR`). Long write: type 0x39, d0/d1 = length.
- **Read** (vendor `dsim_read_data`): drain `DSIM_RXFIFO`, clear
  `INTSRC.RX_DATA_DONE`, send "set max return size" (0x37) and a DCS read
  (0x06) with BTA, wait for `RX_DATA_DONE`, read `DSIM_RXFIFO` (0x60). The
  8895 vendor code does not reset the RX FIFO (`#if !CONFIG_SOC_EXYNOS8895`).
- **Brightness = AOR only.** The panel's brightness on this model is gamma
  (0xCA, computed from MTP by the vendor dimming code) + AOR (0xB1, lines
  per frame the OLEDs are dark) + ELVSS, not DCS 0x51. The driver keeps the
  gamma S-Boot loaded and only moves AOR between 0x0B80 (vendor 2-nit value)
  and 0x000C (vendor max), behind level-2 key `F0 5A 5A` … `F0 A5 A5`, then
  `F7 03` (gamma/AOR update) to latch it. That is what the vendor tables do
  at low brightness anyway.
- **Probe** reads the current AOR (S-Boot leaves 0x047D on this phone → 156)
  and the power mode (DCS 0x0A → 0x9C = sleep out, display on), so probing
  changes nothing on screen.
- **Off:** key1 `9F A5 A5`, `28` (display off), key1 `9F 5A 5A`, one frame,
  `10` (sleep in), 120 ms. **On:** `11`, 120 ms, AOR, key1, `29`, key1. Sleep
  in/out keeps the panel registers (no power cut), so no init sequence is
  needed.
- `.shutdown` turns the panel off, so poweroff/reboot don't leave a frozen
  image.

Checks before probing: DSIM PLL stable (`LINK_STATUS3` bit 0) and command
mode (`DSIM_CONFIG` bit 18 clear), else `-ENODEV`.

The fbdev blank path (`fb_bl_notify_blank`) is not used: it needs
`CONFIG_FB_BACKLIGHT`, and its use-count logic ignores a first blank that
comes before any unblank. `s8-displayd` drives `bl_power` instead.

### Trying DCS commands by hand

The driver started as `busybox devmem` writes from a shell; that is still the
quickest way to test a new command (the driver uses the same FIFO, but only
when sysfs is written):

```sh
D=0x12870000
w(){ busybox devmem $((D+$1)) 32 $2; }
w 0x58 0x2805          # DCS short write 0x28 = display off
w 0x58 0x2905          # display on
w 0x5c 0x005A5AF0; w 0x58 0x0339          # F0 5A 5A (long write, 3 bytes)
w 0x5c 0x00800BB1; w 0x58 0x0339          # B1 0B 80 (AOR = very dim)
w 0x58 0x0003F715                         # F7 03 (latch)
w 0x5c 0x00A5A5F0; w 0x58 0x0339          # F0 A5 A5
```

## Power key and idle: `s8-displayd`

Static C daemon, `/usr/local/sbin/s8-displayd`, started by
`s8-displayd.service` (only if `/sys/class/backlight/panel/bl_power`
exists). Options, set with `systemctl edit s8-displayd`:

| Option | Default | Meaning |
|---|---|---|
| `-l ms` | 2000 | power key hold time for poweroff |
| `-i s` | 300 | idle time before display off (0 = never) |
| `-d s` | 10 | dim this long before going off |
| `-b n` | 10 | brightness while dimmed |
| `-w` | off | a touch wakes the display (default: power key only) |

- It **grabs the gpio-keys device** (`EVIOCGRAB`). Without that, the VT
  keyboard handler turned the volume keys into escape sequences (`^[[26~`)
  on the login console, and logind would act on the power key too. Only
  gpio-keys is grabbed (not any device with a power key, which a USB
  keyboard can have).
- It watches `/dev/input` with inotify: hot-plugged USB keyboards and mice
  count as activity, and a key press or mouse move wakes the display.
- While the display is off it also grabs the touchscreen, so touches don't
  reach whatever is on the dark screen.
- `10-s8-powerkey.conf` sets logind's `HandlePowerKey=ignore` and
  `HandlePowerKeyLongPress=poweroff`. That only matters if the daemon is not
  running (the grab goes away with it): then a short press does nothing and
  a 5 s hold powers off. Before this, logind's default powered off on a
  short press.

## Power off (patches 0013, 0014)

The firmware has PSCI 0.1 only (no SYSTEM_OFF/RESET). Mainline's
`exynos8895.dtsi` includes `exynos-syscon-restart.dtsi`: `syscon-reboot`
(SWRESET, works) and a `syscon-poweroff` that clears bits 0x5200 of
`PS_HOLD_CONTROL` (0x330c, reads 0x5300 here) and returns. On this phone
that left the kernel with nothing to do but `do_exit()` PID 1 → panic,
screen frozen.

Samsung's `sec_reboot.c` explains why PS_HOLD alone is not enough: the PMIC
stays on while the **power key is held** (the key that just asked for the
poweroff) and while a **charger** is plugged in. Samsung then reboots into
its charging mode, which on our boot.img would just boot Linux again.

`drivers/power/reset/exynos8895-poweroff.c` (`samsung,exynos8895-poweroff`,
child of the PMU syscon; the generic node is disabled):

1. waits (≤10 s) for the power key to be released,
2. clears PS_HOLD_CONTROL bit 8 (PS_HOLD data, as the vendor does),
3. if still alive after 1.5 s: halts in a loop. Unplugging the charger
   then cuts the power; a power key press sets PS_HOLD again and does
   SWRESET (boots normally).

The power key line belongs to gpio-keys; the driver finds it through
`gpio_device_find_by_fwnode()` + `gpio_device_get_desc()` and only reads it,
so it never competes with gpio-keys for the request.

## UFS oops on power off (patch 0015)

The first poweroff attempts also hit this, captured over netconsole:

```
Internal error: synchronous external abort: 0000000096000210 [#1] SMP
pc : exynos_ufs_ctrl_clkstop+0x10/0xa0
lr : exynos_ufs_setup_clocks+0xb8/0x100
 ufshcd_setup_clocks / ufshcd_suspend / ufshcd_wl_shutdown / device_shutdown / kernel_power_off
```

`ufshcd_setup_clocks()` turns the clocks off, then calls the variant hook
with POST_CHANGE, which reads `HCI_CLKSTOP_CTRL`. On the 8895 `core_clk` is
`UFS_EMBD_I_ACLK`, the HCI bus clock, so the read faults. New option
`EXYNOS_UFS_OPT_HCI_NEEDS_CORE_CLK` (8895 only) moves the HCI clock-stop
setup to PRE_CHANGE when turning off and POST_CHANGE when turning on.

### Getting logs from a hang (WSL2 host)

WSL2 is NATed and can't receive the phone's netconsole, but Windows is on
the same Wi-Fi and can. A PowerShell UDP listener on Windows
(`System.Net.Sockets.UdpClient` on port 6666, appending to a file under
`C:\Users\Public`) plus netconsole on `wlp1s0` (configfs, `remote_mac` from
`ip neigh`) worked. A normal `systemctl poweroff` stops Wi-Fi before the
kernel part, so trigger that part directly: `sync; echo u >
/proc/sysrq-trigger; echo o > /proc/sysrq-trigger`. Add `initcall_debug=1`
(`/sys/module/kernel/parameters/initcall_debug`) to log every device
shutdown. ramoops did not survive the forced reset. Netconsole over the
USB link (usb0) is in HANDOFF-UFS.md.

## Limits and next steps

- **DECON/DSIM keep running** while the panel sleeps with its output on
  (60 Hz frames into a sleeping panel, `bl_power` 4 alone). With the
  output off (sway `output DSI-1 power off`, as `s8-panel-auto` does when
  the TV is on) patch 0061 masks DECON0's TE trigger
  (`HW_SW_TRIG_CONTROL`: `HW_TRIG_MASK_DECON` set, `HW_TRIG_EN` clear,
  as vendor `decon_reg_set_trigger()`) after a black frame is latched;
  `exynos8895_decon.panel_off_stop=0` turns that off. Untested on the
  phone. The vendor masks after every update (frames only on change);
  ours still sends 60 frames/s while the output is on. The full path, DECON/DSIM initialised by
  Linux plus an S6E3HA6 panel driver (mainline has neither), is the real
  fix.
- **Brightness range** is bounded by S-Boot's gamma: 255 is AOR 0x000C on
  that gamma (≈1.6× the boot level), not the panel's 420-nit or HBM
  levels, which need the vendor gamma computation from MTP.
- Brightness 0 is the dimmest level (AOR 0x0B80), not off; use `bl_power`.
- No suspend: "display off" saves the panel's power only.
- Direct scanout: patches 0076-0077 (see above), untested.
- Power off without a charger: not tested yet.
- The halted "off" state while charging busy-waits on one CPU (the others
  are stopped).
