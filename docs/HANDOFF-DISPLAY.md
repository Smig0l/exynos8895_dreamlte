# Handoff: panel brightness, display on/off, power key, power off

Status 2026-12-07: **works on SM-G950F**, tested docked (charger connected).

| What | How |
|---|---|
| Brightness | `/sys/class/backlight/panel/brightness`, 0–255, luminance linear in the value. Saved/restored across boots by `systemd-backlight@backlight:panel` |
| Display off/on | `/sys/class/backlight/panel/bl_power` (4 = off, 0 = on): DCS display off + sleep in / sleep out + display on |
| Power key, short press | display off ↔ on (`s8-displayd`) |
| Power key, 2 s hold | "*** Powering off ***" on tty1, then `systemctl poweroff` |
| Volume up/down | brightness up/down (~20 % steps) while the display is on |
| Idle | dim after 290 s without touch/key input, display off at 300 s |
| `poweroff` | without charger: the phone switches off. With charger: panel dark, CPUs halted; unplugging switches it off, a power key press boots again |
| `reboot` | mainline `syscon-reboot` (PMU SWRESET), unchanged |

Pieces: kernel patches 0011–0015, `scripts/rootfs-files/s8-displayd.{c,service}`,
`scripts/rootfs-files/10-s8-powerkey.conf` (logind drop-in).

## Panel: brightness and on/off over the S-Boot DSIM (patches 0011, 0012)

Mainline has no DECON/DSIM DRM driver for the 8895. S-Boot sets up DECON +
DSIM for the S6E3HA6 panel (command mode, DSC 3 slices: `DSIM_RESOL` reads
480×2960) and simpledrm scans out its framebuffer. DECON keeps sending
frames, and the DSIM accepts SFR packets in between, so a driver can talk
DCS to the panel without touching the pipeline setup.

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
quickest way to test a new command (stop nothing, the driver uses the same
FIFO but only when sysfs is written):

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
  on the login console, and logind would act on the power key too.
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

Not tested yet: power off **without** a charger (expected to switch off).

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
shutdown. ramoops did not survive the forced reset.

## Zero-copy panel KMS (patches 0040, 0041): works, committed

**Result 2026-12-07 (kms3 image, driver bound by hand over ssh):**

- Probe found S-Boot's setup as expected: `DECON0 ctrl 0x113 bg 0xb9005a0
  win_en 0x100000 chmap 0x500000 trig 0x1281 irq_en 0x303011; G0 en 0x4 con
  0x2000000 base 0xcc000000`. simpledrm went away, fb0 = `exynos8895drmfb`,
  connector `DSI-1`, card2 (panfrost = card1).
- The first flip latched: `update_req 0x80000020` right after the write,
  0 afterwards, G0 base = CMA 0xF0200000. **No `IDMA_SFR_UPDATE_FORCE`
  needed** (open question 1).
- **SPI 143/144 are right** (GIC hwirq 175/176). ~61 Hz each (open question 2).
- **DECON sends frames continuously** (HW trigger by TE, even with
  `TRIG_AUTO_MASK_EN`): random data written to /dev/fb0 showed up without a
  flip, so fbcon and other direct fbdev writes work.
- sway (`s8-desktop`, new `s8-sway.conf` with `DSI-1`): GBM allocates LINEAR
  XR24 buffers on card2, Panfrost renders into them, commits succeed. With
  fullscreen vkcube for 10 s: DECON IRQs 1232 (2 lines, ≈61 Hz), sway 18 %
  CPU, **no kernel copy worker** (was ≈1 core with simpledrm), G0 flips
  between CMA buffers (0xF0200000, 0xF2400000, …).
- Final patch 0040: takeover at boot is on by default again (`enable=0`
  keeps simpledrm), XRGB8888 only (ARGB dropped: window 5 does not blend,
  and DRM warned about alpha without a blend property), probe steps at
  debug level. kms4 (`out/new-boot-panel-kms4.img`) dropped ARGB8888, which
  broke glmark2; final image **`out/new-boot-panel-kms5.img`** (md5
  3506f8fd…, kernel #47): ARGB8888 back with blend mode "None".

**Tests on kms4 (booted on the driver, 2026-12-07), each ≤60 s:**

| test | result |
|---|---|
| boot | takeover at 0.61 s (simpledrm at 0.47 s), our card = card1, panfrost = card0; no flip timeouts; CMA 210 of 256 MB free with sway |
| vkmark in sway, PanVK (`PANVK_DEBUG=sync`), 1440×2880, `fifo` | cube **60.0 FPS**, phong **60.0 FPS** (16.667 ms): vsync pacing from our flip events works |
| same, `mailbox` | cube 298 FPS, phong 224 FPS rendered; display stays at 60 Hz |
| panel off/on (`bl_power` 4 → 0) during vkmark `fifo` | stays at 60 FPS, panel comes back, no errors. DECON keeps making frames with the panel asleep (482 IRQs in 4 s), so the 50 ms timer is not even needed |
| `systemctl stop/start s8-desktop` × 3 | G0 switches sway buffer ↔ fbcon buffer (0xF0100000) each time, no errors, CMA free unchanged (no leak) |
| sway `output DSI-1 power off/on` | off → G0 = 0xCC000000 (S-Boot buffer, black), on → back to sway's buffer |
| `glmark2-es2-drm` on card1 (kms4) | **failed**: `Failed to create FB: -22`. glmark2 (and legacy AddFB depth 32) uses ARGB8888, which kms4 had dropped. kms5 brings ARGB8888 back with a "pixel blend mode" property that only offers "None" (window 5 does not blend), which also silences DRM's warning |
| `glmark2-es2-drm --winsys-options=drm-device=/dev/dri/card1` on **kms5** (sway stopped) | works, 1440×2960 fullscreen on the panel: build **847**, phong **456**, texture **685** FPS, score 661. No "alpha exposed" warning at boot. glmark2's FPS is the render rate (it does not wait for every flip); the panel still shows 60 Hz |

PanVK settings are now in the rootfs: `scripts/rootfs-files/s8-panvk.sh` →
`/etc/profile.d/`, sourced by `s8-desktop` for the sway session.

History: compiles (W=1 clean), series 0001-0041 applies and
reverts cleanly. First image `out/new-boot-panel-kms.img` (md5 a353e95b…,
takeover at boot) **hung**: screen stuck on uniLoader's "booting kernel",
no ssh on USB or Wi-Fi, no log. **Cause: a broken kernel config, not the
driver.** A `make olddefconfig` run on the *unpatched* tree (to compile-test
the driver) dropped every option the patches add (MFD_MAX77865, PCIE,
poweroff, thermal, backlight, S2MM005, CPUPM), and the builds after it
answered N to them. The second image (kms2, takeover off) hung the same way.
Rule: never run Kconfig targets on the bare tree with `linux/out/.config`;
to rebuild the config, delete it and let `build-all.sh` run
`config-dreamlte.sh` with the patches applied (stdin `</dev/null`).
Third image `out/new-boot-panel-kms3.img` (md5 c5439eaf…): config rebuilt
(same as the last good one plus DECON + CMA 256 MB), takeover **off by
default**, progress messages in probe. It should boot like before. Then,
over ssh, with `dmesg -w` running in a second session:

```sh
echo 1 > /sys/module/exynos8895_decon/parameters/enable
# optional: echo 0 > /sys/module/exynos8895_decon/parameters/irqs  (timer only)
echo 12860000.display-controller > /sys/bus/platform/drivers/exynos8895-decon/bind
```

`drivers/gpu/drm/exynos8895/exynos8895_decon.c`, DRM driver `exynos8895`,
DT node `display-controller@12860000` (`samsung,exynos8895-decon-sboot`).
It replaces simpledrm's per-frame CPU copy:

- **Keeps S-Boot's pipeline** (DECON0 command mode, TE trigger, window 5
  PD_FUNC_COPY, DSIM + DSC, panel). It never starts or stops the DECON.
- **Flip** = DPU DMA G0 (`0x128B1000`): `IN_CON` format (4 = XRGB8888,
  0 = ARGB8888), `SRC_SIZE` = height | pitch/4 (any pitch that is a multiple
  of 4), `IMG_SIZE` 1440×2960, `IN_BASE_ADDR_Y` = GEM DMA address, then
  `SHADOW_REG_UPDATE_REQ` |= GLOBAL | WIN5. The hardware latches it at the
  next frame start.
- **Buffers**: GEM DMA (CMA, 32-bit mask, the DPU sysmmus are in bypass),
  dumb buffers with PRIME, so wlroots/GBM + Panfrost render straight into
  the scanout buffer. `CMA_SIZE_MBYTES` 32 → **256** (17 MB per buffer).
- **Vblank**: DECON0 frame start + frame done IRQs (SPI 143/144, vendor
  `decon_f` order, both go to one handler that reads `INTERRUPT_PENDING`).
  The flip event is sent only when `SHADOW_REG_UPDATE_REQ` reads back 0.
  A 50 ms timer sends it anyway when there are no frames (panel asleep via
  `bl_power`: no TE, no frames).
- **Off** (CRTC/plane disable, poweroff): G0 goes back to S-Boot's buffer
  at 0xcc000000 (`memory-region = <&cont_splash_mem>`), cleared to black.
- **simpledrm** is removed at probe (`aperture_remove_conflicting_devices`).
  `exynos8895_decon.enable=0` on the cmdline keeps simpledrm.
- **Probe check**: refuses (`-ENODEV`, simpledrm stays) unless DECON0 is
  enabled, BG = 1440×2960 and window 5 is on. It logs the DECON0/G0
  registers it found (`DECON0 ctrl … trig … irq_en …`).
- Connector `DSI-1` (simpledrm's was `Unknown-1`), 1440×2960@60, 70×143 mm.
  `s8-sway.conf` configures both names; touch maps to `DSI-1`.

Open questions for the first boot (all answered in the results above: no
force bit needed, SPI 143/144 correct, XRGB on G0 fine):

1. Does a G0 write + shadow request take effect at the next frame (vendor
   flow), or does the IDMA need `IDMA_SFR_UPDATE_FORCE` (`IDMA_ENABLE`
   bit 4)? Symptom: the picture never changes after the first modeset.
2. Are SPI 143/144 really frame start/done for DECON0? Symptom: flips
   complete only through the 50 ms timer (≈20 fps), and
   `/proc/interrupts` stays at 0 for both.
3. XRGB8888 (format 4) on G0: S-Boot uses ARGB (0). Window 5 copies
   without blending, so either should look the same.

Test plan (over ssh, each step ≤60 s; fallback image from TWRP:
the previous `new-boot.img`):

```sh
dmesg | grep -i -E "exynos8895-decon|simple-framebuffer|simpledrm|drm"
#   expect "DECON0 ctrl 0x113 bg 0xb9005a0 win_en 0x100000 …", then
#   "[drm] Initialized exynos8895 1.0.0 …" and fbcon on fb0 from it
ls -l /sys/class/drm/card*/device/driver       # one card exynos8895-decon, one panfrost
grep -E " (143|144) " /proc/interrupts        # counts rise while flipping
timeout 20 modetest -M exynos8895 -s <conn>@<crtc>:1440x2960 -v  # page flips, prints fps (expect ~60)
busybox devmem 0x128B1040 32                  # G0 base: a CMA address, not 0xcc000000
systemctl start s8-desktop                    # sway on DSI-1; scroll in Firefox
top -b -n 1 | head -15                        # no kworker eating a core while scrolling
```

If it hangs or shows garbage: boot the old image, or add
`exynos8895_decon.enable=0` to the cmdline (uniLoader/DT `bootargs`).

## Direct scanout (2026-12-12): not happening

Goal K9 of HANDOFF-CPU §0.11 (phone 1, kernel #66, Chromium kiosk
fullscreen on DSI-1): sway renders every frame on the GPU (3.2-3.8 s of
GPU time per 10 s), instead of handing Chromium's buffer to the plane.

1. At scale 3 the panel is 480×986.67 logical, so the fullscreen window
   is 1440×2958: wlroots logs "Primary buffer size mismatch". Scale 4
   (360×740, Android's logical size) removes the message, but sway's GPU
   time stays.
2. The software cursor ("Falling back to software cursor on output
   DSI-1"): hidden (`seat seat0 hide_cursor 100`), no change.
3. **Chromium's buffers are larger than the output**: its ARGB8888
   dmabufs are 2000×2960, 2080×3328, 2560×3040 … cropped by a viewport
   (WAYLAND_DEBUG; opaque region set, no subsurfaces). The plane here
   scans out a whole buffer only, and debugfs `framebuffer` lists only
   sway's three 1440×2960 XR24 swapchain buffers: wlroots never tries a
   Chromium buffer.

To get it: source crop (and pitch) support in the plane of patch 0040
(src-x/y/w/h into the DPP/IDMA), plus an output size the window matches
(scale 4, or a mode/scale that divides evenly). The driver also exposes a
second plane (`plane-1`), unused so far.

## Limits and next steps

- **DECON/DSIM keep running** while the panel sleeps (60 Hz frames into a
  sleeping panel). Stopping the DECON trigger would save power but needs
  the DECON registers worked out; the full DRM driver is still the real fix.
- **Brightness range** is bounded by S-Boot's gamma: 255 is AOR 0x000C on
  that gamma (≈1.6× the boot level), not the panel's 420-nit or HBM
  levels, which need the vendor gamma computation from MTP.
- Brightness 0 is the dimmest level (AOR 0x0B80), not off; use `bl_power`.
- No suspend: "display off" saves the panel's power only.
- **simpledrm copies every frame on the CPU** (measured 2026-12-07).
  GPU rendering works without kmsro: sway renders on Panfrost into
  simpledrm's dumb buffers (HANDOFF-GPU.md §0.2f). simpledrm then copies the
  damaged area into the S-Boot framebuffer at 0xcc000000 in its atomic
  commit (a kworker). When scrolling, the whole screen is damaged:
  1440×2960×4 = 17 MB per frame. Sampling `/proc/<kworker>/stack` during a
  60 fps Firefox scroll put every sample in
  `drm_sysfb_plane_helper_atomic_update` → `drm_fb_xrgb8888_to_argb8888`
  (`_line` + `memcpy_toio`). That costs about **one CPU core**, and
  scrolling feels slow even though Firefox reaches 60 rAF/s with the GPU
  at 260 MHz. Two reasons:
  - the DT declares the framebuffer as `a8r8g8b8`, while wlroots renders
    XRGB8888. So simpledrm converts every pixel (sets alpha) instead of a
    plain `drm_fb_memcpy`.
  - the framebuffer node uses `reg`, so simpledrm maps it as I/O memory
    (`devm_ioremap_wc`) and writes with `memcpy_toio`. With `memory-region =
    <&cont_splash_mem>` (the reserved, no-map node at the same address,
    already in the DT) it would use `devm_memremap(MEMREMAP_WC)` and a
    normal memcpy.

  **Quick fix (not done; the user chose the DP/DECON driver instead):** add
  `memory-region = <&cont_splash_mem>` and, if the DECON ignores the alpha
  byte, `format = "x8r8g8b8"`. Check first: DECON0 is at 0x12860000.
  `WIN_CONTROL_0(win)` = +0x1000 + win×0x30, bits 11:8 = blend function
  (`WIN_FUNC`), and alpha select is in `WIN_CONTROL_1`. The DPP IDMA
  `IN_CON` (+0x8) bits 15:11 = format (0 = ARGB8888, 4 = XRGB8888). S-Boot
  drives the panel from DPP G0 / window 5 (HANDOFF-HDMI.md step 1). If the
  window blends per pixel, alpha 0 makes the screen transparent. Expected
  gain: roughly half the copy cost. The copy itself stays.
  **Real fix:** a DECON0 KMS path that points the DPP at the GPU's buffer
  (zero copy, real vblank). Written as patches 0040/0041, see "Zero-copy
  panel KMS" above; the DP driver can reuse its DECON/DPP code
  (HANDOFF-HDMI.md part 3).
- The halted "off" state while charging busy-waits on one CPU (the others
  are stopped).
