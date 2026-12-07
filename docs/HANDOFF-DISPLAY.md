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
  (zero copy, real vblank). It shares DECON/DPP code with the DP driver
  (HANDOFF-HDMI.md part 3).
- The halted "off" state while charging busy-waits on one CPU (the others
  are stopped).
