# Handoff: Galaxy S8 (dreamlte) mainline — GPU (Mali-G71 MP20), 3D, Mesa/Vulkan, hardware video

Study file (2026-12-07). Nothing here is implemented yet. It records what
the hardware is, what the vendor kernel does, what mainline Linux (7.4-rc5,
`linux/` @ d14d00a5fea1) and Mesa (main, 2026-12-07) already support, and
the work list. Written from sources only: the "runtime checks" in §7 have
to be run on the phone before code is written against them.

Read [HANDOFF-CPU.md](HANDOFF-CPU.md) first: GPU frequency goes through
the same ACPM firmware interface as CPU frequency, so that work is shared.

## 0. Status (2026-12-07): G0 done, first Panfrost image built

**This section overrides the older text below where they disagree.**

HDMI/DP (HANDOFF-HDMI.md part 3) does **not** block the GPU: the first
milestones are headless (render node only), and the internal panel already
has a KMS device (simpledrm).

### 0.1 Runtime checks (§7), read on the phone with kernel #36

| Register | Value | Result |
|---|---|---|
| PMU G3D CONFIGURATION / STATUS (0x164840E0/E4) | 0xF / 0x3000F | **G3D is on**. S-Boot leaves *every* PMU power domain on (0x16484000-0x164841E0 all 0xF) |
| CMU_G3D +0x140 (PLL_CON0_PLL_G3D) | 0xA0A00412 | enabled, locked, mux = PLL; M=160 P=4 S=2 → **260 MHz** (= vendor start clock). The pmucal names are right: +0x140 is the PLL, +0x148 is CON2. `cmucal-sfr.c`'s 0x120 reads 0 |
| CMU_G3D +0x100 (MUX_CLKCMU_G3D_SWITCH_USER) | 0x10 | bus clock from CMU_TOP (`gout_cmu_g3d_switch` 800 MHz) |
| CMU_G3D gates 0x2004-0x2030 / QCH 0x3010-0x302c | 0x00200000 / 0x003F0003 | gates on, Q-channels in HW mode |
| chipid LOT ID (0x10000004 [19:0]) | 0x65FA2 | not the "first lot": the fuse is at 0x1000A024 |
| dead-core fuse 0x1000A024 | **0x0** | **no dead cores**: vendor mask = full 0x17771777, no core-mask quirk needed on this unit |
| GPU_ID | 0x60A00001 | G71 (0x60A0 & 0xf00f = 0x6000), r0p0, status 1 |
| SHADER_PRESENT | 0x17771777 | 20 cores |
| **L2_PRESENT** | **0x1** | **one core group**: Panfrost uses all 20 cores, no multi-group work |
| COHERENCY_FEATURES | 0x0 | not IO-coherent: no `dma-coherent`, the G71 ACE quirk does not apply |
| AS_PRESENT / JS_PRESENT | 0xFF / 0x7 | 8 address spaces, 3 job slots |
| THREAD_MAX / MMU_FEATURES | 0x180 / 0x2830 | 384 threads, VA 48 / PA 40 bits |
| ACPM clk `g3d` (clk_summary) | rate 0 | FREQ_GET returns 0, as for the CPU domains before the CMU readback |

Other findings: the PMU domains at 0x16484200+ read 1/1 (probably not
power domains). On another S8 the fuse may not be 0: then add a quirk
(§2, "Fused-off shader cores").

### 0.2 Step G3a: probe only (`out/new-boot-gpu-probe.img`, md5 72aacc83…)

- Patch **0036** (`arm64: dts: exynos8895: add the Mali-G71 GPU`):
  `gpu@13900000`, `"samsung,exynos8895-mali", "arm,mali-bifrost"` (+ the
  binding enum), IRQs job 60 / mmu 61 / gpu 59, clock = ACPM `DVFS_G3D`.
  **No OPP table** (Panfrost skips devfreq with `-ENODEV`, the GPU stays
  at S-Boot's 260 MHz) and **no power domain** (nothing in Linux turns
  pd_g3d off; `pd_ignore_unused` is on the command line anyway).
- Config: `DRM_PANFROST=y` (pulls in `DRM_SCHED`); nothing else changed.
- Userspace on the phone (installed with apt): Mesa 25.0.7
  `libgl1-mesa-dri` (has `panfrost_dri.so`), `libegl-mesa0`, `libgbm1`,
  `mesa-utils-bin` (eglinfo), `glmark2-es2-drm`.
- Fallback if it does not boot: flash `new-boot-cpu-idle-on.img` (#36) from
  TWRP (it's on the SD).

Test plan (over ssh):

```sh
dmesg | grep -i -E "panfrost|mali"   # mali-g71 id 0x6000 major 0x0 minor 0x0 status 0x1,
                                     # shader_present 0x17771777, l2_present 0x1, Initialized panfrost
ls -l /dev/dri/                      # card0 = simpledrm, card1 + renderD128 = panfrost
cat /sys/kernel/debug/dri/*/name
EGL_PLATFORM=surfaceless eglinfo -B  # renderer "Mali-G71 (Panfrost)", GLES 3.1
glmark2-es2-drm --off-screen         # may pick simpledrm/kms_swrast: check the renderer line
dmesg | tail                         # job faults / MMU faults / timeouts
```

**Result (kernel #37, 2026-12-07): works.**

- Panfrost: `mali-g71 id 0x60a0 major 0x0 minor 0x0 status 0x1`,
  `shader_present=0x17771777 l2_present=0x1`, `Initialized panfrost 1.7.0
  ... on minor 1`. `card0` = simpledrm, `card1` + `renderD128` = panfrost.
  "clock rate = 0" (ACPM g3d FREQ_GET) and "supply mali not found" are
  harmless.
- **Mesa 25.0.7 (trixie) rejects this GPU** and falls back to llvmpipe
  ("failed to create dri2 screen"). The 8895's G71 reports product ID
  **0x60a0** (arch 6.0, *arch rev 0xA*). The kernel masks the ID with 0xf00f;
  Mesa ≤ 25.2 compares it exactly against 0x6000. Mesa ≥ 25.3 masks
  ARCH_MAJOR|ARCH_MINOR|PRODUCT_MAJOR. I confirmed the cause with an
  LD_PRELOAD shim that rewrote the ID; after that, 25.0.7 rendered on the
  GPU.
- Fix: **Mesa 26.1.6 from trixie-backports**
  (`/etc/apt/sources.list.d/trixie-backports.list`; `apt -t
  trixie-backports install libgl1-mesa-dri libegl-mesa0 libgbm1
  mesa-vulkan-drivers`). Add it to `scripts/build-rootfs.sh` when the rootfs
  is rebuilt.
- With 26.1.6: `eglinfo -B -p surfaceless` → **Mali-G71 MC20 (Panfrost)**,
  OpenGL ES 3.1, GL 3.1 core. `glmark2-es2-drm --off-screen` at 1440×2960
  with the GPU at 260 MHz: build 271 FPS, shading/phong 197, texture 288.
  No job/MMU faults.
- I stopped the full glmark2 suite early, so there is no long stability run
  yet. Vulkan (PanVK 26.1, `mesa-vulkan-drivers` installed) is not tried
  yet.

### 0.2b Step G3b: devfreq (`out/new-boot-gpu-devfreq.img`, md5 c14038a4…)

- Patch **0037** (`arm64: dts: exynos8895: add the GPU OPP table`):
  `gpu_opp_table` with 260/338/385/455/546 MHz (the vendor levels up to
  `gpu_max_clock`). opp-microvolt comes from this phone's fvmap (706.25 mV,
  and 712.5 mV at 546). It is only used by the energy model, because the
  APM sets the G3D voltage itself (the vendor driver only calls
  `cal_dfs_set_rate(ACPM_DVFS_G3D)`). The node also gets `#cooling-cells`
  for G5.
- There is no clk-acpm change. g3d has no CMU readback, because CMU_G3D is
  inside pd_g3d and reading it would hang once G3c can power that domain
  off. `clk_get_rate` returns the last rate set (0 before the first set),
  so devfreq starts at 260 MHz and the first ACPM g3d request happens at
  probe.
- Config: `PM_DEVFREQ`, `DEVFREQ_GOV_SIMPLE_ONDEMAND`,
  `DEVFREQ_GOV_USERSPACE` and `DEVFREQ_THERMAL` were already on, so nothing
  changed.
- Risk: no ACPM g3d rate request has been sent before. If the boot hangs at
  panfrost probe, go back to `new-boot-gpu-probe.img`.
- **Rootfs:** `scripts/build-rootfs.sh` now adds trixie-backports and
  installs Mesa from it (`MESA=` list).

Test plan:

```sh
dmesg | grep -i -E "panfrost|devfreq"           # no "Couldn't set recommended OPP"
G=/sys/class/devfreq/13900000.gpu
cat $G/available_frequencies $G/governor $G/cur_freq
pll() { v=$(busybox devmem 0x13800140 32); m=$(( (v>>16)&0x3ff )); p=$(( (v>>8)&0x3f )); s=$(( v&7 )); echo "$v -> $(( 26*m/(p<<s) )) MHz"; }
echo userspace > $G/governor
for f in 260000000 338000000 385000000 455000000 546000000; do
  echo $f > $G/userspace/set_freq; sleep 0.2; echo "$f: $(cat $G/cur_freq) PLL $(pll)"
  glmark2-es2-drm --off-screen -b build:duration=3 | grep FPS   # FPS should scale with f
done
echo simple_ondemand > $G/governor
glmark2-es2-drm --off-screen -b build:duration=10 & sleep 5; cat $G/cur_freq; wait; sleep 2; cat $G/cur_freq
cat $G/trans_stat; ls /sys/class/thermal/ | grep cooling; grep . /sys/class/thermal/cooling_device*/type
```

**Result (kernel #38, 2026-12-07): every test passed.**

- Probe: the first ACPM g3d request (260 MHz) happened at probe with no
  error. devfreq `13900000.gpu` starts at 260 MHz on `simple_ondemand`.
- Each OPP pinned with the userspace governor, read back from PLL_CON0
  (CMU_G3D+0x140), with `glmark2 build` FPS at 1440×2960:

  | Set | PLL_CON0 | PLL rate | FPS |
  |---|---|---|---|
  | 260 MHz | 0xA0A00412 | 260 | 308 |
  | 338 MHz | 0xA0680411 | 338 | 380 |
  | 385 MHz | 0xA0940511 | 384.8 | 418 |
  | 455 MHz | 0xA08C0411 | 455 | 455 |
  | 546 MHz | 0xA0A80411 | 546 | 541 |
  | 260 MHz again | 0xA0A00412 | 260 | 312 |

- simple_ondemand: 546 MHz within 1 s of load, back to 260 MHz 2 s after
  it ends. trans_stat is clean.
- Cooling: `cooling_device0` = `devfreq-13900000.gpu`, max_state 4. No
  zone uses it yet, and `gpu-thermal` has only the 110 °C critical trip.
- 60 s at 546 MHz (phone docked, ambient ~42 °C at idle): the GPU zone
  went 45 → 47 °C at 539 FPS, with no job/MMU faults.
- G3D voltage not measured. The APM sets it; checking it would need the
  S2MPS17 buck readback.

### 0.2c Overclocking and voltage readback (study + debug image)

**ECT (voltage tables).** It is inside the S-Boot image on the UFS boot LUN
`/dev/sdb` (4 MiB; "PARA" header at 0x45c00, version 003j, blocks PLL DVFS
ASV GEN NEWTIME THERMAL MINLOCK). Parser:
`scratchpad tools/ect_asv.py` (vendor `ect_parser.c` layout, parser v3 =
one byte × 6.25 mV per entry). Do not commit the dump: it is Samsung's
bootloader. `dvfs_g3d`: 16 ASV groups, 9 levels, 8 tables.

- This chip matches **table 7, group 1** exactly (fvmap = ECT for all six
  levels). Group 0 has the highest voltages, so group 1 is a poor bin.
- **683/764/839 MHz: `level_en = 0` in every table, and 0 µV in every
  group.** Only table 0 group 0 has 768.75/781.25/793.75 mV (looks like
  characterization data). The fvmap's 625 mV for these levels is filler. If
  we requested them through ACPM, the APM would set **625 mV** and the GPU
  would crash. So **> 572 MHz is not possible with the APM owning BUCK6.**
  It would need our own BUCK6 control (ACPM PMIC writes) that the APM does
  not undo on the next g3d change, and BUCK6's vendor limit is 850 mV.
- **572 MHz:** `level_en = 0` too (Samsung caps at 546), but it has a real
  voltage in every group, and the APM fvmap gives 737.5 mV on this chip. So
  this is the one overclock step the firmware supports: +4.8 %.

**vdd_g3d** = S2MPS17 **BUCK6** (vendor `regulator-max-microvolt` 850 mV),
`B6OUT1` = reg 0x24 in the PMIC block (type 1). V = 300 mV + sel × 6.25 mV.
B6OUT2 (0x25) is the DVS-pin voltage (`dvs_en = 0`, unused). BUCK6 on/off
follows the G3D power domain (`g3d_en`). The APM writes it over SPEEDY; Linux
reads it through ACPM PMIC channel 2 (mainline `acpm_pmic_read_reg`, same
message layout as the vendor `acpm_mfd`).

Debug image `out/new-boot-gpu-oc-dbg.img` (md5 b29c7626…) = 0001-0037 +
`patches/debug/0038` (read-only debugfs `/sys/kernel/debug/exynos-acpm/pmic`:
`echo "1 24" >` it, then `cat`) + `patches/debug/0039` (a 572 MHz
OPP at 737.5 mV). Test: the voltage per OPP, and glmark2 stability at 572
MHz.

**Result (kernel #40, 2026-12-07):**

- BUCK6 per OPP, read through ACPM (userspace governor): 260/338/385/455 →
  0x41 = **706.25 mV**, 546 → 0x42 = **712.5 mV**, 572 → 0x46 =
  **737.5 mV**, back to 260 → 706.25 mV. This is exactly the fvmap (ECT
  table 7 group 1), so the APM applies its own table. (B6OUT2 = 0x48,
  B6CTRL 0x23 = 0xb8.)
- 572 MHz pinned for 110 s of `glmark2 build`: **558 FPS** (541 at 546),
  GPU zone 40 → 48 °C (docked), 737.5 mV the whole time, no faults.
- **Decision (user): keep 546 MHz as the default maximum.** 572 stays in
  `patches/debug/0039` (+3 % FPS for +3.5 % voltage, above Samsung's cap).
  Look at it again once GPU throttling (G5) exists.

### 0.2d Step G5: GPU throttling (`out/new-boot-gpu-thermal.img`, md5 a94991e5…)

- Vendor (`exynos8895.dtsi` `tmuctrl_2: GPU@10084000`, zone `GPU`): the GPU
  zone reads TMU SUB probe 0 (`sensors = <1>`, a bit mask), which is the probe
  our `gpu-thermal` zone already uses. The vendor uses power_allocator with
  an "active" trip at 78 °C (IPA control temperature), a **passive trip at
  88 °C**, and a 115 °C hot trip. Its throttle levels (`gpu_cooling_table`,
  `gpu_temp_throttling`) are 546 → 455 → 385 → 338 → 260 MHz, which are
  exactly our OPPs.
- Patch **0038** (`arm64: dts: exynos8895: throttle the GPU`): `gpu-alert`
  passive trip at 88 °C (hysteresis 5 °C) with a cooling map to `&gpu` (the
  Panfrost devfreq cooling device, which got `#cooling-cells` in 0037).
  step_wise, as for the CPU zones; the 110 °C critical trip is kept. No
  power_allocator: it would need `sustainable-power` and a calibrated GPU
  power coefficient (vendor `gpu_power_coeff = 625` is in kbase units).
- Built from 0001-0038 (normal build, not the debug one): **no 572 MHz
  OPP**. The kernel only changes the DT. The image is on the SD as
  `/mnt/sdlogs/new-boot-gpu-thermal.img`. Fallback: `new-boot-gpu-devfreq.img`.
- Name clash: `patches/debug/0038-DEBUG-acpm-debugfs-pmic-read.patch` has the
  same number. Both apply together (different hunks), and the debug one
  sorts first.

Test plan:

```sh
G=/sys/class/devfreq/13900000.gpu
for z in /sys/class/thermal/thermal_zone*; do echo $z $(cat $z/type) $(cat $z/temp); done
Z=$(grep -l '^gpu-thermal$' /sys/class/thermal/thermal_zone*/type | xargs dirname)
grep . $Z/trip_point_*_type $Z/trip_point_*_temp      # passive 88000, critical 110000
ls -l $Z | grep cdev; cat $Z/cdev0/type               # devfreq-13900000.gpu
cat $G/max_freq                                       # 546000000
# 1) emulation, with GPU load (step_wise only steps while the trend rises, so raise it in steps)
glmark2-es2-drm --off-screen -b build:duration=60 >/dev/null & 
sleep 3; for t in 89000 91000 93000 95000 97000; do echo $t > $Z/emul_temp; sleep 1; echo "$t: state $(cat $Z/cdev0/cur_state) max $(cat $G/max_freq) cur $(cat $G/cur_freq)"; done
echo 0 > $Z/emul_temp; sleep 2; echo "off: state $(cat $Z/cdev0/cur_state) max $(cat $G/max_freq)"
wait
# 2) real heat: GPU + 4 big-core busy loops for a few minutes, log temp/state/freq every 2 s
for c in 1 2 3 4; do taskset -c $c sh -c 'while :; do :; done' & done
glmark2-es2-drm --off-screen -b build:duration=300 >/dev/null &
for i in $(seq 150); do echo "$(cat $Z/temp) $(cat $Z/cdev0/cur_state) $(cat $G/cur_freq)"; sleep 2; done
pkill -x glmark2-es2-drm; kill %1 %2 %3 %4
```

Expected: with emulation the cooling state rises 1 → 4 (max_freq 455 → 260
MHz), then goes back to 0 / 546 MHz. Do not emulate ≥ 110000 (critical
trip, the phone powers off). The real-heat run may never reach 88 °C while
docked (60 s of GPU load only reached 47 °C).

**Result (kernel #41, 2026-12-07): passed.**

- `gpu-thermal` = thermal_zone6: trip 0 passive 88000, trip 1 critical
  110000, step_wise, `cdev0` = `devfreq-13900000.gpu` (max_state 4) on trip
  0. All 9 zones 40-43 °C at idle. max_freq 546 MHz.
- Emulation under `glmark2 build`: 89 °C → state 1 / 455 MHz, 91 → 2 / 385,
  93 → 3 / 338, 95 → 4 / 260 (it stays at 4 for 97 and 99). Falling: 92 → 3,
  85 → 2, 82 (below 88 − 5 hysteresis) → 0 / 546 MHz. emul_temp 0 → 546 MHz.
  The GPU's own frequency followed the cap each time. No faults, 476 FPS
  average over the 40 s run.
- Real heat (GPU + 4 big-core busy loops): the user stopped it after a few
  minutes. Afterwards the GPU zone read 62 °C with no throttling (state 0), so
  88 °C was not reached while docked. The per-step log was lost (output
  buffering). No faults in dmesg.

### 0.2e Step G6: Vulkan (PanVK, Mesa 26.1.6), userspace only

No kernel change (kernel #41). On the phone: `apt install vulkan-tools vkmark`.

```sh
export VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/panfrost_icd.json XDG_RUNTIME_DIR=/tmp
PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1 vulkaninfo --summary
PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1 vkmark --winsys headless -s 1440x2960 -b cube:duration=4
dmesg | grep -c "js fault"
```

**Result (2026-12-07): works, with a sync bug.**

- Without the env variable PanVK refuses v6 (`VK_ERROR_INCOMPATIBLE_DRIVER`).
  With it: `Mali-G71 MC20`, driver panvk 26.1.6, **apiVersion 1.0**, 135
  device extensions, among them `VK_KHR_swapchain`,
  `VK_EXT_image_drm_format_modifier`, `VK_EXT_external_memory_dma_buf` and
  `VK_KHR_dynamic_rendering`. `VK_KHR_display` is listed too.
- `vkmark --winsys headless` at 1440×2960 with the GPU at 260 MHz (devfreq
  idle): **score 523** (vertex 561-575, texture 628-632, gouraud 509,
  blinn-phong 487, phong 393, cel 403 FPS).
- **Job faults:** every draw scene logs `js fault, js=0/1,
  status=DATA_INVALID_FAULT` at about 50-80 per second (roughly 1 frame in
  8). The frames still finish and vkmark keeps running. The `clear` scene
  logs none. **With `PANVK_DEBUG=sync` there are 0 faults** (cube: 493 FPS
  against 733), and `-p fifo` doesn't help. So it is a race between
  submits (a descriptor or buffer reused while the GPU still reads it),
  either in PanVK on v6 or in vkmark's headless backend. GLES (glmark2,
  sway) never faults, so the kernel side is fine. Not chased further:
  nothing in the desktop uses Vulkan. Next step if needed: Mesa main, a
  `deqp-vk` subset, and a Mesa issue with the G71 tag.
- **Use:** GLES for everything (wlroots, browsers). Vulkan is for experiments
  only, with `PANVK_DEBUG=sync` when correct output matters.

### 0.2f Step G7: compositor on the GPU (sway, wlroots 0.18)

Packages: `sway swaybg foot seatd wvkbd grim wlr-randr fonts-dejavu-core`
(no Xwayland). The session runs as root through **seatd**, because there is
no logind session over ssh or from a systemd unit.

```sh
LIBSEAT_BACKEND=seatd WLR_RENDERER=gles2 WLR_RENDER_DRM_DEVICE=/dev/dri/renderD128 sway
```

**Result (2026-12-07): works on the internal panel.**

- wlroots: KMS = card0 (simpledrm, connector `Unknown-1`, 1440×2960@60).
  Renderer = GLES2 on renderD128, `Mali-G71 MC20 (Panfrost)`, GLES 3.1.
  The GBM allocator opens **card0** (Mesa's dumb-buffer GBM backend for
  simpledrm) and allocates LINEAR XR24 scanout buffers there. Panfrost
  imports them as dmabufs and renders into them directly, so wlroots does no
  extra copy. The only copy left is simpledrm's damage copy to the real
  framebuffer in the kernel.
- `Failed to parse EDID` (simpledrm has none) and `Failed to connect to user
  bus` (swaybar tray) are harmless.
- Load, foot running `top -d 0.2`, over 10 s: **sway 2.6 % CPU with Panfrost
  against 4.6 % with pixman**. foot uses ~20 % either way (it draws its text
  on the CPU). The GPU stays at 260 MHz. **0 job faults.**
- Screenshots come from `grim` (`XDG_RUNTIME_DIR=/run/user/0
  WAYLAND_DISPLAY=wayland-1 grim x.png`) and show the panel output.

**Session files** (`scripts/rootfs-files/`, installed by `build-rootfs.sh`,
copied to the phone by hand for now):

| File | Installed as | What |
|---|---|---|
| `s8-desktop` | `/usr/local/bin/` | env (seatd, GLES on renderD128 or pixman with `S8_RENDERER=pixman`) + `sway -c /etc/s8/sway.conf`. `WLR_DRM_DEVICES` stays unset, so a new KMS device (DP) is picked up automatically |
| `s8-sway.conf` | `/etc/s8/sway.conf` | `Unknown-1` scale 3, `DP-1` scale 1 to its right, touch mapped to the panel, tabbed layout, top bar 40 px |
| `s8-bar` | `/usr/local/bin/` | swaybar status (i3bar JSON + click events): tap **term** = new foot, tap **kbd** = toggle wvkbd (SIGRTMIN), battery % (`+` charging, `=` full), clock |
| `s8-desktop.service` | `/etc/systemd/system/` | `systemctl start s8-desktop` on tty1, conflicts with getty@tty1 and restarts it on stop. **Not enabled** |

Tested: `systemctl start s8-desktop` → bar + foot + wvkbd shown, keyboard
toggle works, `systemctl stop` brings getty back. Not tested yet: typing on
wvkbd by touch, a USB keyboard/mouse in the session, s8-displayd blanking
while sway runs. Next for the desktop: a non-root user and the DP output
(HANDOFF-HDMI.md part 3, requirements below).

**Later results (2026-12-07):** touch, wvkbd typing, the bar buttons (after
the s8-bar stdin fix) and a reboot straight into the desktop all work.
`s8-desktop.service` is a logind session now (`PAMName=login`): before
that, every root ssh login mounted a fresh `/run/user/0` over sway's
sockets. **Firefox ESR 153** runs with "Compositing: WebRender" (hardware)
and WebGL on the Mali-G71. A scripted scroll page (`window.scrollBy`
every rAF) holds **60 fps**, the GPU stays at 260 MHz, and Firefox uses
~30 % CPU. Scrolling still feels slow: the bottleneck is **simpledrm's CPU
copy** (about one core of kworker time, xrgb→argb conversion + memcpy_toio,
details in HANDOFF-DISPLAY.md "Limits and next steps"), not the GPU.
vkmark FIFO through sway shows the same: 19 fps on screen for a 1440×2955
window, 57 fps for 720×1476.

**What the DP KMS driver needs for this to work on the monitor** (also in
HANDOFF-HDMI.md):

- Dumb buffers that the DPP can scan out (contiguous below 4 GiB, pitch =
  width × 4) and **PRIME export** of them: GEM DMA helpers give both.
  wlroots then allocates on the DP card through GBM, exactly as on
  simpledrm, and Panfrost renders into those buffers (Panfrost has its own
  MMU, so any dmabuf works).
- Reject framebuffers with modifiers other than LINEAR, or with pitch ≠
  width × 4, in atomic check, so wlroots falls back cleanly.
- No Mesa change is needed for wlroots. kmsro (EGL directly on the KMS card,
  e.g. `kmscube`) only matters for other clients, and then only if the
  driver is not called `exynos` (§4).
- Connector type DisplayPort, so the name is `DP-1` and matches
  `s8-sway.conf`.

### 0.2g Power findings (2026-12-12, phone 1, kernel #66, panel)

Details in HANDOFF-CPU §0.11 (goals K4, K5, K9).

- **pd_g3d off when idle is worth ~0.02 W** (1.10 → 1.08 W, desktop
  stopped, by hand with the vendor g3d_off steps). Panfrost's runtime
  suspend (mainline, 50 ms autosuspend) already powers the shader cores
  and L2 down. The domain and PLL cycle by hand worked (EMBEDDED_G3D STATUS
  0x001C0000 off, 0x0003000F on; CMU_G3D +0x140 PLL lock bit 29 clears and
  comes back; +0x148 already reads 0x10000001 while on) and the GPU
  rendered afterwards. G3c is low priority.
- **GPU → MIF vote (0053): no clear gain from lowering it** on a 60 fps
  fullscreen page at 1440×2960, where the GPU sits at 546 MHz: MIF capped
  at 1014 MHz kept 60 fps at the same power within noise; at 676 MHz
  power rose (memory-bound). A bandwidth-driven MIF governor would be the
  real fix.
- **sway composites every frame** (3.2-3.8 s of GPU time per 10 s against
  15-21 s for Chromium, from Panfrost fdinfo with `profiling` = 1): no
  direct scanout, see HANDOFF-DISPLAY "Direct scanout".
- Recurring `js fault ... DATA_INVALID_FAULT` (once with a sched timeout)
  when Chromium starts and now and then while it draws; the page keeps
  running.

### 0.3 Next steps

| Step | What |
|---|---|
| G3b | OPP table 260-546 MHz on ACPM g3d (tests G3D DVFS through the APM), `simple_ondemand` devfreq; check the PLL_G3D readback (+0x140) per OPP; add a CMU readback for g3d to clk-acpm like the CPU one |
| G3c | `pd_g3d` power domain (exynos5433-pd + the CMU pre/post writes of §3) and runtime PM, so the GPU is off when idle. Part of the power work list, HANDOFF-CPU §0.10 (P5) and goal K4 of §0.11: measured by hand at ~0.02 W, low priority (§0.2g); the other unused domains (MFC, G2D, cam/ISP, DSP, VPU) are off since patch 0048 (IVA not yet). Since patch 0053 the GPU devfreq raises the MIF minimum (vendor gpu_dvfs_table): vkmark 1040 with MIF scaling, 492 when MIF only followed the CPUs |
| G5 | done: patch 0038, passed on hardware (§0.2d) |
| G6 | done: PanVK runs (Vulkan 1.0, vkmark 523), job faults without `PANVK_DEBUG=sync` (§0.2e) |
| G7 | done on the panel: sway on Panfrost + simpledrm, `s8-desktop` session (§0.2f). Monitor waits for the DP KMS driver |

## 1. Where we are today (original study, see §0)

| Item | State | Notes |
|---|---|---|
| GPU driver | ❌ | `config-dreamlte.sh` disables `DRM_PANFROST` (and Panthor, Lima) |
| GPU DT node | ❌ | not in mainline `exynos8895.dtsi` |
| G3D power domain | ❌ | no PD driver/nodes; unknown whether S-Boot leaves G3D on (probably off) |
| G3D clock | ❌ | only via ACPM (`dvfs_g3d`), not implemented; mainline has no CMU_G3D driver |
| Display for GPU output | ⚠️ | simpledrm on the S-Boot framebuffer, no DECON KMS driver (HANDOFF-DISPLAY.md) |
| Mesa | n/a | Debian trixie's Mesa has Panfrost; nothing tested |
| Hardware video (MFC) | ❌ | `-d MEDIA_SUPPORT`; no MFC/IOMMU nodes; no CMU_MFC driver |
| IOMMU (SysMMU) | ❌ | no `EXYNOS_IOMMU`, no SysMMU nodes |
| G2D, scaler, JPEG | ❌ | not started |

## 2. GPU hardware (vendor DT + vendor Mali platform code)

| | Value |
|---|---|
| GPU | **Mali-G71 MP20** (Bifrost 1st gen, "tMIx", GPU_ID product 0x6000, arch **v6**) |
| Registers | 0x13900000, size 0x5000 |
| IRQs | SPI 60 = JOB, SPI 61 = MMU, SPI 59 = GPU (vendor order `JOB, MMU, GPU`) |
| Power domain | `pd_g3d`, PMU `EMBEDDED_G3D_CONFIGURATION` 0x164840E0, `STATUS` 0x164840E4, LOCAL_PWR_CFG = 0xF |
| CMU | CMU_G3D at 0x13800000 (PLL_G3D, `MUX_CLKCMU_G3D_SWITCH_USER`, bus gates). No Linux clock driver |
| Clock / voltage | only through ACPM DVFS domain `dvfs_g3d` (index 4, `ACPM_DVFS_G3D` 0x0B040004). The vendor GPU node has **no `clocks`**: it calls `cal_dfs_set_rate(ACPM_DVFS_G3D, rate)`. Voltage (buck for G3D) is set by the APM. `dvs_g3dm` (index 8) is a separate "GPU memory DVS" switch |
| Frequencies (kHz) | table: 839000 764000 683000 572000 546000 455000 385000 338000 260000; vendor limits **max 546000, min 260000**, start 260000 |
| Thermal | TMU at 0x10084000 probe 0 (SPI 452); passive trip 88 °C; throttle steps 546/455/385/338/260 MHz |
| Power coefficient | `gpu_power_coeff = <625>` (vendor IPA) |
| Bus QoS | per GPU frequency a MIF/CPU minimum (e.g. 546 MHz → MIF ≥ 1794 MHz) |
| Coherency | not stated in the DT (no `dma-coherent`). Panfrost reads `COHERENCY_FEATURES` and has a G71 ACE quirk; check at runtime |
| Protected mode | `exynos_smc(SMC_PROTECTION_SET, ...)` only for secure rendering (DRM video). Not needed |

### Fused-off shader cores (important)

The vendor platform code (`vendor-kernel/drivers/gpu/arm/b_r16p0/platform/exynos/mali_kbase_platform.c`,
`gpu_core_mask_set()`) does **not** trust `SHADER_PRESENT`: it reads a
"GPU dead core" fuse and builds a reduced core mask:

- LOT ID at `0x10000004` (chipid) bits [19:0]; if 0x3A8D3 ("first lot"),
  dead-core info at `0x1000903C` bits [27:8], else at **`0x1000A024`**.
- Full mask is **0x17771777** (20 cores: per 16-bit half 1+3+3+3 cores in
  4 "stacks"). Dead cores are cleared from it, and partially dead stacks
  are reduced to a usable pattern (0xb→3, 0xd/0x9/0x5→1).
- The result goes into `kbdev->pm.debug_core_mask`, i.e. **powering a
  fused-off core is avoided** (could hang or fault).

Mainline Panfrost has no such hook: it powers `shader_present & core_mask`.
A vendor quirk is needed (`panfrost_compatible.vendor_quirk` or a new
"core mask from nvmem/syscon" mechanism), or read the fuse once on the phone
and hardcode the mask in a DT property for this chip as a first step.

### Two core groups?

The mask layout (bits 0-15 and 16-31) suggests the G71 MP20 is built as
two halves. Mainline Panfrost **only uses the first core group** when
`L2_PRESENT` has more than one bit (`panfrost_get_core_mask()`,
`"using only 1st core group (N cores from M)"`). If `L2_PRESENT` reads
0x1 there is a single L2 and all (alive) cores are usable; if it reads e.g.
0x10001, Panfrost will run on ≤10 cores until multi-core-group support is
added (kbase handles this with affinity per job slot). **Check at runtime**
(§7) — this decides how much GPU performance to expect.

### Vendor driver

`vendor-kernel/drivers/gpu/arm/b_r16p0/` (Arm kbase Bifrost r16p0, Android
userspace blob ABI) with the Samsung platform layer in `platform/exynos/`
(DVFS governor, PM QoS, IPA, `gpu_exynos8895.c` in `tMIx/r*p0/`). Not
reusable for Mesa: kbase has a different UAPI than Panfrost. Useful only as
a register/sequence reference (power on/off, core mask, DVFS table).

## 3. Mainline kernel status for this GPU

| Piece | Mainline status | Work for the 8895 |
|---|---|---|
| Panfrost G71 support | ✅ `GPU_MODEL(g71, 0x6000)`, `hw_features_g71`, `hw_issues_g71` (TMIX_8463, TMIX_8438), r0p0-05dev0 extra issue, JM coherency quirk | none for the core driver; check the revision printed at probe |
| DT compatible | generic `arm,mali-bifrost` | `compatible = "samsung,exynos8895-mali", "arm,mali-bifrost"` + binding entry; interrupts named `job`, `mmu`, `gpu` (binding order); the binding **requires `clocks`** |
| Power domain | `samsung,exynos5433-pd` matches the CONFIGURATION/STATUS pattern | the vendor G3D on-sequence also flips CMU_G3D bits around power up/down (`g3d_on`/`g3d_off` in `cal-if/exynos8895/pmucal_local_exynos8895.h`: writes at 0x13800140/0x13800148/0x13800100 before power on, reversed after power off). Either a pmdomain variant with these "pre/post" writes, or a minimal CMU_G3D clock driver whose mux/PLL enable is handled by genpd clocks. **Note:** `cmucal-sfr.c` names 0x13800120 as `PLL_CON0_PLL_G3D` and 0x13800100 as `PLL_CON0_MUX_CLKCMU_G3D_SWITCH_USER`; the pmucal sequence writes 0x140/0x148 — verify which register is what before porting |
| Clock | ACPM clock (`clk-acpm`) | needs the 8895 ACPM stack (HANDOFF-CPU.md §3 steps 1-2); then `clocks = <&acpm_ipc EXYNOS8895_CLK_ACPM_DVFS_G3D>` |
| Regulator | Panfrost's `mali` supply is optional | none (APM sets the voltage) |
| devfreq | Panfrost devfreq from OPP table + `simple_ondemand` | OPP table 260/338/385/455/546 MHz (opp-microvolt from the ECT, only for the energy/cooling model); `#cooling-cells` + thermal zone (needs the TMU driver) |
| Core mask | — | quirk for the fuse (above) |
| Multi core group | only 1st group | maybe needed (above) |
| IOMMU | Mali has its own MMU | none (no SysMMU in front of G3D in the vendor DT) |
| Runtime PM | Panfrost supports it | autosuspend delay ~50 ms like vendor `gpu_runtime_pm_delay_time` |

Kernel config to add (and remove from the `-d` list):
`DRM_PANFROST`, `PM_DEVFREQ`, `DEVFREQ_GOV_SIMPLE_ONDEMAND`,
`DEVFREQ_THERMAL`, `PM_GENERIC_DOMAINS`, `EXYNOS_PM_DOMAINS`, `PM` (runtime
PM), plus the ACPM options from HANDOFF-CPU.md. Panthor is for v10+
(CSF) and does not apply.

**Can the GPU be brought up before ACPM works?** Possibly, for a first
"does it probe" test: if the G3D PLL is left running by the bootloader at
some rate, Panfrost can probe with a dummy fixed clock (DT `fixed-clock`)
and no devfreq. If PLL_G3D is off (likely, since S-Boot does not use the
GPU), the GPU must be clocked first: either through ACPM (`FREQ_REQ` on
index 4) or by programming PLL_G3D directly (vendor PLL table
`pll_g3d_rate_table` in `cmucal-node.c`; but then the APM does not know
and does not raise the G3D voltage → only safe at the lowest step).
ACPM first is the clean order.

## 4. Userspace: Mesa (OpenGL / GLES / Vulkan / OpenCL)

From Mesa main (`docs/drivers/panfrost.rst`, `src/panfrost/model/pan_model.c`,
`src/panfrost/vulkan/panvk_physical_device.c`):

| API | G71 (Bifrost v6) | Notes |
|---|---|---|
| OpenGL ES | **3.1** | Panfrost Gallium driver; conformance is only claimed for G52 (v7) |
| desktop OpenGL | **3.1** | |
| Vulkan (PanVK) | **1.3, experimental** | refuses to load on v6 unless `PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1` |
| OpenCL | 3.0 via Rusticl | `RUSTICL_ENABLE=panfrost` |

- G71 is in Mesa's model table (`BIFROST_MODEL(PAN_PROD_ID(6,0,0), "G71", ...)`,
  no anisotropic filtering, tile buffer 4096). Mesa CI runs **G72** (the
  other v6 GPU) for GLES, not G71: expect G71-specific bugs. Known G71 vs
  G72 differences that Mesa handles through the model table are minor;
  hardware errata are handled in the kernel (`hw_issues_g71`).
- Mesa needs only `/dev/dri/renderD128` from Panfrost. Version: Debian
  trixie ships Mesa 25.0.x; PanVK on v6/v7 has changed a lot since then.
  For Vulkan tests build Mesa main (meson `-Dgallium-drivers=panfrost
  -Dvulkan-drivers=panfrost`; LLVM needed at build time for the CL
  compilers; native build on the phone is slow, cross-build with
  `-Dmesa-clc=system -Dprecomp-compiler=system` as in the Mesa doc).
- Debug env: `PAN_MESA_DEBUG=...`, `PANVK_DEBUG=startup`, `MESA_DEBUG=1`.

### Getting pixels on the screen

Mesa's **kmsro** pairs a display-only KMS driver with the render-only GPU.
Its list of KMS drivers includes `exynos` but **not `simpledrm`**. So with
today's display stack:

1. **Headless / offscreen** works without display changes: EGL on GBM over
   renderD128 or surfaceless (`eglinfo`, `EGL_PLATFORM=surfaceless`,
   `glmark2-es2-drm --off-screen`, `vulkaninfo`, Mesa's deqp runners) →
   first test. (`kmscube` needs a KMS device that kmsro knows, so not yet.)
2. **Wayland compositor with GPU rendering + copy to simpledrm**: wlroots
   (sway/cage) can render on one device and display on another
   (`WLR_RENDER_DRM_DEVICE=/dev/dri/renderD128`, primary DRM = simpledrm).
   Whether simpledrm can import the GPU's dma-bufs (or wlroots falls back
   to a CPU copy) has to be tested. Expect a CPU copy of 1440×2960×4 bytes
   (17 MB) per frame at worst.
3. **Proper path**: an 8895 DECON/DSIM KMS driver (README goal 1 /
   HANDOFF-DISPLAY.md). If it is named `exynos` (extending
   `drivers/gpu/drm/exynos`) kmsro picks it up automatically; a new driver
   name needs a one-line Mesa change (`src/gallium/targets/dril/meson.build`
   kmsro list, see Mesa commit `cff7de4bb597e9` mentioned in the Panfrost doc).

## 5. Hardware video encode/decode (MFC v11)

| | Value (vendor DT/driver) |
|---|---|
| Block | MFC at **0x13CE0000** (size 0x10000), SPI 208, `ip_ver = <15>`, version register reads 0x1100 (`IS_MFCV11X`) |
| Power domain | `pd_mfc` (PMU PD list, `exynos8895-pm-domains.dtsi`) |
| Clocks | `GATE_MFC` ("aclk_mfc") in CMU_MFC at 0x13C00000 (no mainline driver); bus frequency 89-667 MHz through the INT domain (ACPM devfreq), `clock_rate = 400 MHz` |
| IOMMU | two SysMMUs: 0x13C80000 (SPI 198/199, MFC0) and 0x13CA0000 (SPI 201/202, MFC1), gates `GATE_SMMU_MFCD0/1`; secure bases 0x13C90000/0x13CB0000 |
| Firmware | `mfc_fw.bin` via `request_firmware()` (stock: `/vendor/firmware/mfc_fw.bin`, from the official firmware's vendor/system image), max 1 MB. Plain load into a DMA buffer, `RISC_ON`. SMC calls only for DRM/secure playback |
| Decode | H.264 (+MVC), HEVC (Main, **Main10**, range ext. checks), VP8, VP9, MPEG-1/2/4, H.263, VC-1, DivX/XviD (FIMV1-4) |
| Encode | **H.264, HEVC, VP8, VP9**, MPEG-4, H.263; input NV12/NV21/YUV420 and RGB (ARGB32/RGB24/RGB565, converted in the MFC) |
| Size | up to UHD 3840×2160 (`MFC_UHD_RES`) |

### Mainline status

`drivers/media/platform/samsung/s5p-mfc` (V4L2 stateful mem2mem codec)
supports v5, v6, v7, v8 (Exynos5433), **v10** (`samsung,mfc-v10`) and v12
(Tesla FSD). No v11. Register comparison of the vendor `s5p_mfc_regs_v10.h`
(used for v11) with mainline: the 8895 follows the **v8+ layout** (e.g.
`D_CPB_BUFFER_ADDR` 0xF5B0 = mainline `_V8`, decoded/display address block
moved +0x100 vs v6, same as mainline's v8 overrides in
`s5p_mfc_init_regs_v6_plus()`); about 185 of the defines that exist on both
sides have the same offsets and the remaining differences are naming (v6
vs v8 names). So a **"v11" variant based on the v10 one** is realistic:

1. `mfc_drvdata_v11`: version 0x110 (or reuse 0xA0 path with v11
   tweaks), buffer sizes from the vendor `s5p_mfc_buf_size_v6`/v11 tables,
   firmware name (e.g. `s5p-mfc-v11.fw` = the stock `mfc_fw.bin`), `num_clocks`.
2. Diff the command / host interface (`s5p_mfc_cmd*.c`, `s5p_mfc_opr*.c`)
   between vendor v11 and mainline v10: scratch buffer size formulas per
   codec, NAL queue (vendor-only, can be left out), 10-bit and VP9 encode
   registers.
3. Clocks: CMU_MFC gate (new CMU block in `clk-exynos8895.c`, at least
   `GATE_MFC` and the SysMMU gates) or rely on bootloader state +
   `clk_ignore_unused` for a first test (risky: if MFC is powered off by
   then the gates are lost too).
4. Power domain `pd_mfc` (exynos5433-pd style).
5. **SysMMU**: mainline `exynos-iommu` supports SysMMU v1-v7 (v7 VM and
   non-VM layouts, Exynos850). Read `REG_MMU_VERSION` (0x034) of
   0x13C80000 to see the version; the vendor nodes also have a separate
   "secure" register window, which mainline does not touch. Alternatively
   start without the IOMMU using contiguous (CMA) buffers, as s5p-mfc can
   do with `memory-region`s (mainline MFC binding supports reserved memory).
6. Config: `MEDIA_SUPPORT`, `MEDIA_PLATFORM_SUPPORT`, `V4L_MEM2MEM_DRIVERS`,
   `VIDEO_SAMSUNG_S5P_MFC`, `EXYNOS_IOMMU`, `CMA`, `DMA_CMA`.

Userspace for a stateful V4L2 codec: GStreamer `v4l2h264dec`,
`v4l2h265dec`, `v4l2vp9dec`, `v4l2h264enc`, `v4l2vp8enc` (gst-plugins-good
`video4linux2`); FFmpeg `h264_v4l2m2m` / `hevc_v4l2m2m` decoders and
encoders; `v4l2-ctl --list-devices` / `v4l2-compliance` for testing. VA-API
does not apply (no VA driver for V4L2 stateful codecs in Debian).

### Other media blocks (lower priority)

| Block | Vendor | Mainline |
|---|---|---|
| G2D (2D blitter) | `samsung,s5p-fimg2d` at 0x13A30000, SPI 224, `pd_g2d`, 2 SysMMUs (`g2d1shot` driver) | exynos DRM G2D is for older versions; would need a new driver. Low value next to the GPU |
| Scaler (MSCL) | `samsung,exynos5-scaler` at 0x13B10000 (V4L2 m2m) | exynos DRM `exynos5433-scaler` (IPP) is related; check the version register |
| JPEG (SMFC) | `samsung,exynos8890-jpeg` at 0x13B00000 | s5p-jpeg supports up to Exynos5433; SMFC is a different IP |
| Camera ISP (FIMC-IS2) | huge, closed firmware | out of scope |

## 6. Plan (suggested order)

| Step | What | Needs |
|---|---|---|
| G0 | Runtime checks §7 (PD state, PLL_G3D, GPU_ID, L2/SHADER_PRESENT, fuse) | phone |
| G1 | ACPM 8895 stack + clk-acpm (shared with CPU work) | HANDOFF-CPU.md §3 |
| G2 | PD nodes for G3D (and MFC) with the G3D CMU pre/post steps | G0 |
| G3 | DT `gpu@13900000` (`arm,mali-bifrost`), IRQs, `power-domains`, ACPM clock, OPP table; `DRM_PANFROST` on; core-mask quirk | G1, G2 |
| G4 | Test: `dmesg \| grep panfrost` (model, revision, shader/L2 present, core group message), `glmark2-es2-drm --off-screen` or `eglinfo` on the render node, Mesa `deqp-gles2` subset | G3 |
| G5 | GPU devfreq + thermal zone + cooling | TMU driver (HANDOFF-CPU.md §5) |
| G6 | Vulkan: Mesa main, `PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1 vulkaninfo`, `vkcube` offscreen, `deqp-vk` subset | G4 |
| G7 | Display path: wlroots with `WLR_RENDER_DRM_DEVICE`, later DECON KMS + kmsro | G4, display goal |
| V1 | CMU_MFC gates + `pd_mfc` + SysMMU (check version) | G0, G2 |
| V2 | s5p-mfc v11 variant, firmware from stock, decode test with `v4l2-compliance` and GStreamer | V1 |
| V3 | Encoders (H.264/HEVC/VP8/VP9) | V2 |

## 7. Runtime checks to do on the phone first

```sh
# G3D power domain: 0xF = on
busybox devmem 0x164840E4 32
# MFC and other PDs: list from exynos8895-pm-domains.dtsi (0x16484000 + 0x20*n, STATUS at +4)

# CMU_G3D: PLL and mux state (only meaningful while the PD is on)
busybox devmem 0x13800120 32   # PLL_CON0_PLL_G3D per cmucal-sfr.c
busybox devmem 0x13800100 32   # PLL_CON0_MUX_CLKCMU_G3D_SWITCH_USER
busybox devmem 0x13800140 32   # written by the vendor pmucal g3d_on sequence
busybox devmem 0x13800148 32

# GPU fuse / core mask
busybox devmem 0x10000004 32   # LOT ID, bits [19:0] (0x3A8D3 = "first lot")
busybox devmem 0x1000A024 32   # dead core info (other lots); 0x1000903C for the first lot

# Only with the G3D PD on and clocked (else the bus hangs!):
busybox devmem 0x13900000 32   # GPU_ID  (0x6000xxxx expected: major/minor/status)
busybox devmem 0x13900100 32   # SHADER_PRESENT_LO
busybox devmem 0x13900104 32   # SHADER_PRESENT_HI
busybox devmem 0x13900120 32   # L2_PRESENT_LO  (0x1 = one core group)
busybox devmem 0x13900300 32   # COHERENCY_FEATURES

# MFC SysMMU version (MFC PD must be on)
busybox devmem 0x13C80034 32   # REG_MMU_VERSION
```

Reading GPU/MFC registers with the power domain off will hang the bus
(no SError recovery): check the PD STATUS first, every time.

Firmware for later: from the official firmware tarball (see
`scripts/fetch-stock-fw.sh`), the `vendor`/`system` image holds
`mfc_fw.bin`; take it with the same tooling as the Wi-Fi blobs and never
commit it (proprietary, like `firmware/`).

## 8. Vendor source map

| Topic | File |
|---|---|
| GPU DT | `vendor-kernel/arch/arm64/boot/dts/exynos/exynos8895.dtsi` `mali@13900000` (~L778), thermal GPU zone (~L4583, ~L4790) |
| GPU platform | `vendor-kernel/drivers/gpu/arm/b_r16p0/platform/exynos/` (`mali_kbase_platform.c` core mask, `gpu_control.c`, DVFS), `drivers/gpu/arm/tMIx/r9p0/platform/exynos/gpu_exynos8895.c` (clock via `cal_dfs_*`, PD status) |
| G3D power sequence | `vendor-kernel/drivers/soc/samsung/cal-if/exynos8895/pmucal_local_exynos8895.h` (`g3d_on`, `g3d_off`), `cmucal-sfr.c` (CMU_G3D registers) |
| MFC | `vendor-kernel/drivers/media/platform/exynos/mfc/` (`s5p_mfc_regs_v10.h`, `s5p_mfc_common.h`, `s5p_mfc_buf.c` firmware load), DT `mfc0@13CE0000` (~L3758), SysMMUs (~L3871) |
| Mainline GPU | `linux/drivers/gpu/drm/panfrost/` (`panfrost_gpu.c` model table + core group logic, `panfrost_drv.c` compatibles/vendor quirks), `Documentation/devicetree/bindings/gpu/arm,mali-bifrost.yaml` |
| Mainline MFC | `linux/drivers/media/platform/samsung/s5p-mfc/` (`s5p_mfc.c` variants, `s5p_mfc_opr_v6.c`, `regs-mfc-v8.h`, `regs-mfc-v10.h`) |
| Mainline IOMMU | `linux/drivers/iommu/exynos-iommu.c` (v7 layouts) |
| Mesa | `docs/drivers/panfrost.rst`, `src/panfrost/model/pan_model.c`, `src/panfrost/vulkan/panvk_physical_device.c`, `src/gallium/targets/dril/meson.build` (kmsro list) |
