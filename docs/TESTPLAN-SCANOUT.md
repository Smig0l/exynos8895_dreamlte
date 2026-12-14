# Test plan: direct scanout through the DPU sysmmus (patches 0076-0078, s8-gbm-linear)

Goal K9 (HANDOFF-CPU.md §8.3-8.4, HANDOFF-DISPLAY.md "Direct scanout"):
sway should hand the fullscreen Chromium buffer straight to the plane,
instead of compositing it on the GPU every frame.

Two things blocked it:

1. **The DPU read physical addresses only** (sysmmus in bypass), so it
   could scan out only physically contiguous buffers below 4 GiB.
   Chromium's buffers are Panfrost shmem pages, scattered anywhere in RAM:
   0047 refused them, and sway composited.
   **0077** describes SysMMU DPU1 (in front of G0, the panel) and DPU2 (in
   front of G1, DisplayPort), with `iommus` on the display node. **0076**
   keeps the display device runtime-active, so its device links switch the
   sysmmus on. Every buffer, our own and imported, is then mapped
   contiguously in a 32-bit IOVA space. S-Boot's framebuffer at
   0xcc000000, which DECON0 scans out from boot, is mapped 1:1
   (`iommu-addresses`), so the panel never reads an unmapped address.
2. **Chromium's buffers are larger than the window** and cropped by a
   viewport. 0076 programs the crop into the IDMA (`SRC_OFFSET` x/y,
   `SRC_SIZE` = whole buffer, `IMG_SIZE` = shown part), as the vendor
   `dpp_reg_set_size` does. Without scaling, so the cropped size must
   equal the output size.

Written and compile-tested without the phone.

**Undo without rebuilding:** add `iommu.passthrough=1` to the kernel
command line. The sysmmus then get an identity domain (bypass) and
everything behaves as before 0076 (imports refused unless contiguous). The
crop part stays active and is harmless.

**Risk:** with translation on, any DPU read of an unmapped address is a
SysMMU fault, and mainline `exynos-iommu` panics on it ("Unrecoverable
System MMU Fault!"). The phone then reboots 10 s later (watchdog/panic
setup, 0073-0075), and the fault lines (`... READ PAGE FAULT occurred at
0x...`, `AxID ...`) are in ramoops: `s8-crashlog` after the reboot. Keep the
previous `boot.img` next to the new one.

## 1. Boot

```sh
dmesg | grep -iE 'sysmmu|iommu|exynos8895-decon|scanout|System MMU'
ls -l /sys/kernel/iommu_groups/*/devices/
cat /sys/kernel/iommu_groups/*/type
```

Expected:

- `exynos8895-decon ...: scanout through the DPU sysmmus`, then `panel
  scanout taken over from S-Boot` as before, with the panel picture
  unchanged (no flash, no black frame).
- One iommu group containing `12860000.display-controller`, type `DMA`
  (or `DMA-FQ`).
- No `System MMU` fault lines.

Check that the sysmmus really translate (CTRL bit 0 = 1; bypass reads 0x4):

```sh
busybox devmem 0x12910000 32   # DPU1 CTRL: expect bit 0 set
busybox devmem 0x12920000 32   # DPU2 CTRL
busybox devmem 0x12900000 32   # DPU0: no consumer, stays 0x4 (bypass)
```

Result:
Result (2026-12-14, phone 2 docked, TV 1080p30, kernel #77/#78): as
expected. `scanout through the DPU sysmmus`, panel taken over unchanged,
group 0 = `12860000.display-controller`, type DMA; CTRL DPU0 0x4 (bypass),
DPU1 0x5, DPU2 0x5 (translating); scanouts at IOVA 0xfe000000; no SysMMU
faults in any test below. A `late IOMMU probe at driver bind, something
fishy here!` WARN at 0.55 s is fixed by **0078** (kernel #80): exynos-iommu
registered at core_initcall, so the SysMMUs (0.062 s) came before the IOMMU
bus notifier (subsys_initcall, 0.076 s) and the display node, populated in
between, was probed by neither path. Now `platform
12860000.display-controller: Adding to iommu group 0` at 0.083 s, no WARN.

## 2. Panel and TV still work

1. Panel: the desktop draws and updates (move a window, type in foot).
2. Power key: panel off, then on.
3. Dock: the kiosk moves to the TV (DP-1), panel goes dark; undock: the
   panel comes back; dock again.
4. `swaymsg output DP-1 mode 3840x2160@30Hz`, wait 30 s, read the
   underrun counter, then back to `1920x1080@30Hz`:

   ```sh
   grep -i underrun /sys/kernel/debug/dri/1/DP-1/exynos_dp_link
   ```

   The vendor programs TLB prefetch per DMA channel
   (`sysmmu,tlb_property`, PREFETCH_PREDICTION for G0/G1); mainline does
   not. If 4K30 now shows underruns that it did not show before
   (HANDOFF-CPU.md §7.5: 0-1 right after the mode set), prefetch is the
   next thing to add.

Result:
Result: panel output off/on by sway, `systemctl restart s8-desktop` docked
(several times), DP modesets 1280x1024@60 → 1920x1080@30 → 3840x2160@30 →
1920x1080@30: 0 DECON2 underruns, also 25 s at 4K30 (MIF at 1794 MHz then).
Power key, undock/redock not checked (no hands).

## 3. Does sway scan Chromium out directly?

Docked, kiosk running fullscreen on DP-1. Hide the cursor first, because a
software cursor forces composition (the planes have no cursor plane):
`swaymsg 'seat * hide_cursor 1000'`.

```sh
dmesg | grep 'scanout .* shown'
cat /sys/kernel/debug/dri/1/framebuffer | grep -E 'framebuffer|size|allocated by'
```

- The driver logs the first scanout of each CRTC, and the first cropped
  one: `crtc-1: scanout 0x... buffer WxH, shown 1920x1080 at X,Y`. A cropped
  line, or a framebuffer `allocated by` chromium in debugfs, means
  Chromium's buffer was put on the plane.
- sway's own GPU time should drop to almost nothing. Panfrost fdinfo
  (HANDOFF-CPU.md §8.4: 3.2-3.8 s of GPU time per 10 s for sway before):

  ```sh
  P=$(pidof sway); for i in 1 2; do grep -h drm-engine /proc/$P/fdinfo/* 2>/dev/null | awk '{s+=$2} END {print s}'; sleep 10; done
  ```

  (the difference of the two sums, in ns per 10 s).

If nothing changes, find out why wlroots does not try:
`WLR_DRM_DEBUG`-style logs: restart sway with `-d` and look for "direct
scan-out" / "Primary buffer size mismatch" / "Cannot scan out". Typical
causes: the cropped size is not exactly the output size (fractional
scale), a visible cursor or an overlay (bar, notification), or Chromium's
buffer format/modifier (only LINEAR XRGB8888/ARGB8888 are offered).

Result:
Result: **not yet.** sway (wlroots 0.18.2, `sway -d`) tries Chromium's
buffer ~18 times a second and fails before any KMS call:

    [backend/drm/fb.c:172] Buffer format 0x34324241 with modifier 0x800000000000062 cannot be scanned out
    [backend/drm/drm.c:744] connector DP-1: Failed to import buffer for scan-out

1. Format 0x34324241 = ABGR8888 (GLES renders RGBA): the plane offered
   XRGB/ARGB only. **Fixed in 0076** (XBGR8888/ABGR8888 = IDMA format 5,
   kernel #78), not yet visible on the TV in a test because of point 2.
2. Modifier 0x0800000000000062 = ARM AFBC (32x8, split, sparse). The DPU
   reads AFBC only on the VGF channels (vendor `dpp_check_format`), and
   only 16x16 blocks as far as known, so G1 cannot read it. With
   `PAN_MESA_DEBUG=noafbc,linear` for Chromium (`export` in
   `/etc/default/s8-kiosk`) the modifier becomes 0x0810000000000001 (Mali
   16x16 u-interleaved tiling), still not LINEAR: Chromium allocates with
   the compositor's whole modifier list and Panfrost picks a tiled layout
   from it; `linear` only applies to implicit allocations. Chromium does
   not switch to LINEAR by itself (no scanout tranche honoured within a
   minute). Undone afterwards.

**Fixed with `s8-gbm-linear.so`** (rootfs, `/usr/local/lib`), preloaded
into Chromium only by `s8-kiosk` (`S8_KIOSK_LINEAR=0` in
`/etc/default/s8-kiosk` turns it off). Chromium (156, Debian) links libgbm
and allocates with `gbm_bo_create_with_modifiers()` (no usage flags),
offering 8 modifiers; the shim narrows the list to LINEAR when LINEAR is in
it (else, or if that fails, the original list). With
`S8_GBM_LINEAR_LOG=/tmp/gbm.log`: Chromium allocates 1920x1080 (window),
2304x1536, 532x986, 338x89 and 1x1 ABGR8888 buffers through GBM, all
LINEAR now. Result (kernel #78-#80): debugfs lists two AB24 1920x1080
framebuffers imported by sway, **sway uses 0 ns of GPU time per 10 s**
(1.47-1.53 s before), Chromium's GPU process ~13.5 s as before, 0 DECON2
underruns. `seat * hide_cursor 3000` in `/etc/s8/kiosk.conf`: a visible
pointer is drawn by sway and stops the direct scanout.

## 4. Power

Same as TESTPLAN-DOCKED.md test 1, before (`iommu.passthrough=1`, or the
previous kernel) and after, kiosk running, back to back:

```sh
STEPS="kiosk quiet" s8-dock-diag
```

Expected if direct scanout happens: less GPU time and a lower GPU / MIF
average in `kiosk`; `quiet` unchanged.

Result:
Result: kiosk 4.67 W (#76, GPU 377 / MIF 1357 MHz) → 4.68 W (#78, GPU
335 / MIF 1069 MHz), 50 s each: translation through the sysmmus costs
nothing measurable. With direct scanout (s8-gbm-linear), back to back:
**4.66 / 4.62 W** (GPU 312/329, MIF 1080/1122 MHz) vs **4.75 W** composited
(`S8_KIOSK_LINEAR=0`; GPU 352, MIF 1151 MHz): about 0.1 W, near the noise
of one 40 s run (sd ~0.9 W), but the same direction in every run.
