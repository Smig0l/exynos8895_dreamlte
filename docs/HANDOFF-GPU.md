# Handoff: Galaxy S8 (dreamlte) mainline — GPU (Mali-G71 MP20), 3D, Mesa/Vulkan, hardware video

Reference for the GPU and the media blocks: what works, the hardware facts,
the measurements, what failed, and the open work. Started as a study on
2026-12-07 (mainline 7.4-rc5, `linux/` @ d14d00a5fea1, Mesa main of that
day); results up to 2026-12-12.

Read [HANDOFF-CPU.md](HANDOFF-CPU.md) first: GPU frequency goes through
the same ACPM firmware interface as CPU frequency.

## 0. Status

**Works:**

| What | Patch | Notes (section) |
|---|---|---|
| Panfrost on all 20 shader cores, one core group | 0036 | §2. Needs Mesa ≥ 25.3 (ID 0x60a0, §5) |
| devfreq 260-546 MHz through ACPM `g3d`, `simple_ondemand` | 0037 | §2, checked against PLL_G3D per OPP |
| GPU raises the MIF minimum (vendor `gpu_dvfs_table`) | 0053 | §2, §7 |
| Throttling at 88 °C (step_wise, devfreq cooling) | 0038 | §4 |
| GLES 3.1 / GL 3.1 (Mesa 26.1.6 from trixie-backports) | rootfs | §5 |
| Vulkan 1.0 (PanVK), only with env vars, faults without `PANVK_DEBUG=sync` | rootfs | §5 |
| sway desktop rendering on the GPU (`s8-desktop`) | rootfs | §6; panel scanout is zero copy since 0040 (HANDOFF-DISPLAY.md) |

Overclock: 572 MHz works (`patches/debug/0039`), not in the default build
(§3). HDMI/DP never blocked the GPU (render node only).

**Open** (details in §9):

| Item | Priority |
|---|---|
| `pd_g3d` power domain + runtime PM (old step G3c) | written (0066–0068), untested: TESTPLAN-SLEEP.md part A |
| PanVK `DATA_INVALID_FAULT` job faults | low: nothing in the desktop needs Vulkan |
| Core-mask quirk for fused-off shader cores on other units | needed only if a unit has a non-zero fuse |
| MFC v11 hardware video (s5p-mfc variant, CMU_MFC, SysMMU, firmware) | not started |
| G2D, scaler, JPEG | low |
| Direct scanout (sway composites every frame) | HANDOFF-DISPLAY.md "Direct scanout" |

Old step names, for older notes: G0 runtime checks, G3a probe (0036), G3b
devfreq (0037), G3c pd_g3d (open), G5 throttling (0038), G6 Vulkan, G7
compositor; V1-V3 MFC (open).

## 1. GPU hardware

| | Value |
|---|---|
| GPU | **Mali-G71 MP20** (Bifrost 1st gen, "tMIx", arch **v6**). GPU_ID reads **0x60A00001**: product 0x60a0 (arch rev 0xA; kernel masks with 0xf00f → 0x6000), r0p0, status 1 |
| Registers | 0x13900000, size 0x5000 |
| IRQs | SPI 60 = JOB, SPI 61 = MMU, SPI 59 = GPU (vendor order `JOB, MMU, GPU`) |
| Power domain | `pd_g3d`, PMU `EMBEDDED_G3D_CONFIGURATION` 0x164840E0, `STATUS` 0x164840E4, LOCAL_PWR_CFG = 0xF. Read 0xF / 0x3000F at boot: **S-Boot leaves every PMU domain on** (0x16484000-0x164841E0 all 0xF; the ones at 0x16484200+ read 1/1, probably not power domains) |
| CMU | CMU_G3D at 0x13800000 (inside pd_g3d). No Linux clock driver |
| PLL_G3D | **CMU_G3D +0x140 = PLL_CON0_PLL_G3D**, +0x148 = PLL_CON2 (the pmucal names are right; `cmucal-sfr.c`'s 0x120 reads 0). At boot 0xA0A00412: enabled, locked, mux = PLL, M=160 P=4 S=2 → **260 MHz** (= vendor start clock). Rate = 26 MHz × M / (P << S) |
| Bus clock mux | CMU_G3D +0x100 (`MUX_CLKCMU_G3D_SWITCH_USER`) = 0x10: from CMU_TOP (`gout_cmu_g3d_switch`, 800 MHz) |
| Gates / Q-channels | CMU_G3D 0x2004-0x2030 = 0x00200000 (on), QCH 0x3010-0x302c = 0x003F0003 (HW mode) |
| Clock / voltage | only through ACPM DVFS domain `dvfs_g3d` (index 4, `ACPM_DVFS_G3D` 0x0B040004). The vendor GPU node has **no `clocks`**: it calls `cal_dfs_set_rate(ACPM_DVFS_G3D, rate)`. The APM sets the voltage (§2). `dvs_g3dm` (index 8) is a separate "GPU memory DVS" switch |
| Frequencies (kHz) | table: 839000 764000 683000 572000 546000 455000 385000 338000 260000; vendor limits **max 546000, min 260000**, start 260000 |
| vdd_g3d | S2MPS17 **BUCK6** (§2) |
| Thermal | TMU at 0x10084000 probe 0 (SPI 452), §4 |
| Power coefficient | `gpu_power_coeff = <625>` (vendor IPA, kbase units) |
| Bus QoS | per GPU frequency a MIF/CPU minimum (e.g. 546 MHz → MIF ≥ 1794 MHz); patch 0053 implements the MIF part |
| Coherency | `COHERENCY_FEATURES` = 0x0: not IO-coherent, no `dma-coherent`, the G71 ACE quirk does not apply |
| Other IDs (read on the phone) | SHADER_PRESENT 0x17771777 (20 cores), **L2_PRESENT 0x1**, AS_PRESENT 0xFF (8 address spaces), JS_PRESENT 0x7 (3 job slots), THREAD_MAX 0x180 (384), MMU_FEATURES 0x2830 (VA 48 / PA 40 bits) |
| IOMMU | none in front of G3D (Mali has its own MMU) |
| Protected mode | `exynos_smc(SMC_PROTECTION_SET, ...)` only for secure rendering (DRM video). Not needed |

### Fused-off shader cores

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

Mainline Panfrost has no such hook: it powers `shader_present & core_mask`,
and patch 0036 powers all 20 cores.

**Units checked:** LOT ID 0x65FA2 (not the first lot), fuse 0x1000A024 =
**0x0**: no dead cores, full mask, no quirk needed. README notes the same
for the units tested so far.

**Checking another unit** (after the first boot; the chipid/fuse reads are
safe, they are not in pd_g3d):

```sh
busybox devmem 0x10000004 32   # LOT ID, bits [19:0]; 0x3A8D3 = "first lot"
busybox devmem 0x1000A024 32   # dead-core info, other lots
busybox devmem 0x1000903C 32   # dead-core info, first lot only
```

Bits [27:8] of the right word must be clear. If not, the quirk in §9.3 is
needed before that unit runs Panfrost safely.

### Core groups

The mask layout (bits 0-15 and 16-31) suggests two halves, and mainline
Panfrost only uses the first core group when `L2_PRESENT` has more than one
bit (`panfrost_get_core_mask()`, "using only 1st core group"). Here
**L2_PRESENT = 0x1**: one L2, one core group, Panfrost uses all 20 cores.
No multi-group work needed.

### Vendor driver

`vendor-kernel/drivers/gpu/arm/b_r16p0/` (Arm kbase Bifrost r16p0, Android
userspace blob ABI) with the Samsung platform layer in `platform/exynos/`
(DVFS governor, PM QoS, IPA, `gpu_exynos8895.c` in `tMIx/r*p0/`). Not
reusable for Mesa: kbase has a different UAPI than Panfrost. Useful only as
a register/sequence reference (power on/off, core mask, DVFS table).

## 2. Panfrost, devfreq, voltage (patches 0036, 0037, 0053)

**Patch 0036** (`arm64: dts: exynos8895: add the Mali-G71 GPU`):
`gpu@13900000`, `"samsung,exynos8895-mali", "arm,mali-bifrost"` (+ the
binding enum), interrupts named `job` 60 / `mmu` 61 / `gpu` 59, clock =
ACPM `DVFS_G3D` (the binding requires `clocks`). **No power domain** (§9.1).
Config: `DRM_PANFROST=y` (pulls in `DRM_SCHED`).

Mainline needs nothing else for the core driver: `GPU_MODEL(g71, 0x6000)`,
`hw_features_g71`, `hw_issues_g71` (TMIX_8463, TMIX_8438), the r0p0-05dev0
extra issue and the JM coherency quirk are all there. Panthor is for v10+
(CSF) and does not apply.

Probe log: `mali-g71 id 0x60a0 major 0x0 minor 0x0 status 0x1`,
`shader_present=0x17771777 l2_present=0x1`, `Initialized panfrost 1.7.0 ...
on minor 1`. Harmless: "clock rate = 0" (ACPM g3d FREQ_GET returns 0, as
for the CPU domains before their CMU readback) and "supply mali not found"
(the `mali` supply is optional; the APM sets the voltage).

**Patch 0037** (`arm64: dts: exynos8895: add the GPU OPP table`):
`gpu_opp_table` with 260/338/385/455/546 MHz (the vendor levels up to
`gpu_max_clock`), `simple_ondemand`, `#cooling-cells` on the GPU node.
opp-microvolt comes from this phone's fvmap (706.25 mV, 712.5 mV at 546);
it only feeds the energy model, because the APM sets the G3D voltage itself
(the vendor driver only calls `cal_dfs_set_rate(ACPM_DVFS_G3D)`). Config
(`PM_DEVFREQ`, `DEVFREQ_GOV_SIMPLE_ONDEMAND`, `DEVFREQ_GOV_USERSPACE`,
`DEVFREQ_THERMAL`) was already on.

- **No CMU readback for g3d in clk-acpm, on purpose:** CMU_G3D is inside
  pd_g3d, and reading it would hang the bus once pd_g3d can be off.
  `clk_get_rate` returns the last rate set (0 before the first), so devfreq
  starts at 260 MHz and the first ACPM g3d request (260 MHz) happens at
  probe. It works.
- Each OPP pinned with the userspace governor, read back from PLL_CON0,
  `glmark2-es2-drm --off-screen -b build` at 1440×2960:

  | Set | PLL_CON0 | PLL rate | FPS |
  |---|---|---|---|
  | 260 MHz | 0xA0A00412 | 260 | 308 |
  | 338 MHz | 0xA0680411 | 338 | 380 |
  | 385 MHz | 0xA0940511 | 384.8 | 418 |
  | 455 MHz | 0xA08C0411 | 455 | 455 |
  | 546 MHz | 0xA0A80411 | 546 | 541 |
  | 260 MHz again | 0xA0A00412 | 260 | 312 |

- simple_ondemand: 546 MHz within 1 s of load, back to 260 MHz 2 s after
  it ends. trans_stat clean.
- 60 s at 546 MHz (docked, ~42 °C idle): GPU zone 45 → 47 °C at 539 FPS,
  no job/MMU faults.
- Other glmark2 numbers at 260 MHz (first run): build 271 FPS, shading/phong
  197, texture 288. No long full-suite stability run was done.

**MIF vote (patch 0053):** the GPU devfreq raises the MIF minimum (vendor
`gpu_dvfs_table`). vkmark 1040 with MIF scaling, 492 when MIF only
followed the CPUs. Lowering the vote: see §7.

**Voltage (vdd_g3d):** S2MPS17 **BUCK6** (vendor `regulator-max-microvolt`
850 mV), `B6OUT1` = reg 0x24 in the PMIC block (type 1), V = 300 mV + sel ×
6.25 mV. B6OUT2 (0x25) is the DVS-pin voltage (`dvs_en = 0`, unused).
BUCK6 on/off follows the G3D power domain (`g3d_en`). The APM writes it over
SPEEDY; Linux can read it through ACPM PMIC channel 2 (mainline
`acpm_pmic_read_reg`, same message layout as the vendor `acpm_mfd`).
Measured per OPP with `patches/debug/0038` (read-only debugfs
`/sys/kernel/debug/exynos-acpm/pmic`: `echo "1 24" >` it, then `cat`):

| OPP | BUCK6 sel | Voltage |
|---|---|---|
| 260/338/385/455 MHz | 0x41 | 706.25 mV |
| 546 MHz | 0x42 | 712.5 mV |
| 572 MHz (debug OPP) | 0x46 | 737.5 mV |

Exactly the fvmap (ECT table 7 group 1, §3): the APM applies its own table.
Other reads: B6OUT2 = 0x48, B6CTRL (0x23) = 0xb8.

Note: `patches/debug/0038-DEBUG-acpm-debugfs-pmic-read.patch` has the same
number as the throttling patch 0038; both apply together (different hunks),
the debug one sorts first.

## 3. Overclocking study (ECT)

**ECT (voltage tables)** is inside the S-Boot image on the UFS boot LUN
`/dev/sdb` (4 MiB; "PARA" header at 0x45c00, version 003j, blocks PLL DVFS
ASV GEN NEWTIME THERMAL MINLOCK). Layout from vendor `ect_parser.c`, parser
v3 = one byte × 6.25 mV per entry. The ASV parser used here was a
scratchpad tool (`ect_asv.py`); `scripts/ect-parse.py` reads the DVFS
levels and MINLOCK tables. Do not commit the dump: it is Samsung's
bootloader. `dvfs_g3d`: 16 ASV groups, 9 levels, 8 tables.

- This chip matches **table 7, group 1** exactly (fvmap = ECT for all six
  levels). Group 0 has the highest voltages, so group 1 is a poor bin.
- **683/764/839 MHz: `level_en = 0` in every table, and 0 µV in every
  group.** Only table 0 group 0 has 768.75/781.25/793.75 mV (looks like
  characterization data). The fvmap's 625 mV for these levels is filler: a
  request through ACPM would get **625 mV** and crash the GPU. So **> 572
  MHz is not possible while the APM owns BUCK6.** It would need our own
  BUCK6 control (ACPM PMIC writes) that the APM does not undo on the next g3d
  change, and BUCK6's vendor limit is 850 mV.
- **572 MHz:** `level_en = 0` too (Samsung caps at 546), but it has a real
  voltage in every group, and the APM fvmap gives 737.5 mV on this chip: the
  one overclock step the firmware supports (+4.8 %).
- Test (`patches/debug/0039`, a 572 MHz OPP at 737.5 mV): 110 s of `glmark2
  build` pinned at 572 MHz: **558 FPS** (541 at 546), GPU zone 40 → 48 °C
  (docked), 737.5 mV the whole time, no faults.
- **Decision (user): keep 546 MHz as the default maximum.** 572 stays in
  `patches/debug/0039` (+3 % FPS for +3.5 % voltage, above Samsung's cap).
  Could be revisited now that throttling exists.

## 4. Throttling (patch 0038)

Vendor (`exynos8895.dtsi` `tmuctrl_2: GPU@10084000`, zone `GPU`): the GPU
zone reads TMU SUB probe 0 (`sensors = <1>`, a bit mask), the same probe as
our `gpu-thermal` zone. Vendor uses power_allocator with an "active" trip at
78 °C (IPA control temperature), a **passive trip at 88 °C** and a 115 °C hot
trip. Its throttle levels (`gpu_cooling_table`, `gpu_temp_throttling`) are
546 → 455 → 385 → 338 → 260 MHz, exactly our OPPs.

Patch 0038: `gpu-alert` passive trip at 88 °C (hysteresis 5 °C) with a
cooling map to `&gpu` (Panfrost devfreq cooling device
`devfreq-13900000.gpu`, max_state 4), step_wise as for the CPU zones, the
110 °C critical trip kept. No power_allocator: it would need
`sustainable-power` and a calibrated GPU power coefficient (vendor 625 is in
kbase units). The 572 MHz OPP is not in the normal build.

Result: `gpu-thermal` = thermal_zone6 (trip 0 passive 88000, trip 1 critical
110000). All 9 zones 40-43 °C idle.

- Emulation under `glmark2 build`: 89 °C → state 1 / 455 MHz, 91 → 2 / 385,
  93 → 3 / 338, 95 → 4 / 260 (stays 4 at 97 and 99). Falling: 92 → 3, 85 →
  2, 82 (below 88 − 5) → 0 / 546 MHz. The GPU frequency followed the cap
  each time. No faults, 476 FPS average over the 40 s run.
- Real heat (GPU + 4 big-core busy loops, docked, a few minutes): GPU zone
  62 °C, no throttling; 88 °C was not reached.

Re-check (step_wise only steps while the trend rises, so raise the emulated
temperature in steps; **never emulate ≥ 110000**, the critical trip powers
the phone off):

```sh
G=/sys/class/devfreq/13900000.gpu
Z=$(grep -l '^gpu-thermal$' /sys/class/thermal/thermal_zone*/type | xargs dirname)
grep . $Z/trip_point_*_type $Z/trip_point_*_temp; cat $Z/cdev0/type
glmark2-es2-drm --off-screen -b build:duration=60 >/dev/null &
sleep 3; for t in 89000 91000 93000 95000 97000; do echo $t > $Z/emul_temp; sleep 1; echo "$t: state $(cat $Z/cdev0/cur_state) max $(cat $G/max_freq) cur $(cat $G/cur_freq)"; done
echo 0 > $Z/emul_temp; wait
```

## 5. Mesa: GLES, GL, Vulkan

**Mesa version.** The 8895's G71 reports product ID **0x60a0**. The kernel
masks it with 0xf00f; **Mesa ≤ 25.2 compares it exactly against 0x6000**
and rejects the GPU ("failed to create dri2 screen", falls back to
llvmpipe). Mesa ≥ 25.3 masks ARCH_MAJOR|ARCH_MINOR|PRODUCT_MAJOR. Confirmed
with an LD_PRELOAD shim that rewrote the ID: then Debian trixie's 25.0.7
rendered on the GPU. Fix: **Mesa 26.1.6 from trixie-backports**
(`/etc/apt/sources.list.d/trixie-backports.list`; `apt -t
trixie-backports install libgl1-mesa-dri libegl-mesa0 libgbm1
mesa-vulkan-drivers`). `scripts/build-rootfs.sh` adds backports and installs
Mesa from it (`MESA=` list).

Test packages: `mesa-utils-bin` (eglinfo), `glmark2-es2-drm`,
`vulkan-tools`, `vkmark`.

| API | G71 (Bifrost v6) | On the phone |
|---|---|---|
| OpenGL ES | 3.1 (Panfrost Gallium; conformance only claimed for G52/v7) | **works**: `eglinfo -B -p surfaceless` → Mali-G71 MC20 (Panfrost), GLES 3.1 |
| desktop OpenGL | 3.1 | **works** (GL 3.1 core) |
| Vulkan (PanVK) | 1.3 experimental in Mesa main | **1.0** in 26.1.6, only with `PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1`, faults (below) |
| OpenCL | 3.0 via Rusticl (`RUSTICL_ENABLE=panfrost`) | not tried |

- G71 is in Mesa's model table (`BIFROST_MODEL(PAN_PROD_ID(6,0,0), "G71",
  ...)`, no anisotropic filtering, tile buffer 4096). Mesa CI runs **G72**
  (the other v6 GPU), not G71: expect G71-specific bugs. Hardware errata are
  handled in the kernel (`hw_issues_g71`).
- Mesa needs only `/dev/dri/renderD128` (`card1` + `renderD128` =
  panfrost).
- Building Mesa main (if needed for Vulkan): meson `-Dgallium-drivers=panfrost
  -Dvulkan-drivers=panfrost`; LLVM needed at build time for the CL
  compilers; native build on the phone is slow, cross-build with
  `-Dmesa-clc=system -Dprecomp-compiler=system` as in the Mesa doc.
- Debug env: `PAN_MESA_DEBUG=...`, `PANVK_DEBUG=startup`, `MESA_DEBUG=1`.
- Not run yet: Mesa `deqp-gles2` / `deqp-vk` subsets, `vkcube` offscreen.

**Vulkan (PanVK 26.1.6):**

```sh
export VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/panfrost_icd.json XDG_RUNTIME_DIR=/tmp
PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1 vulkaninfo --summary
PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1 vkmark --winsys headless -s 1440x2960 -b cube:duration=4
dmesg | grep -c "js fault"
```

- Without the env variable PanVK refuses v6 (`VK_ERROR_INCOMPATIBLE_DRIVER`).
  With it: `Mali-G71 MC20`, driver panvk 26.1.6, **apiVersion 1.0**, 135
  device extensions, among them `VK_KHR_swapchain`,
  `VK_EXT_image_drm_format_modifier`, `VK_EXT_external_memory_dma_buf`,
  `VK_KHR_dynamic_rendering` and `VK_KHR_display`.
- `vkmark --winsys headless` at 1440×2960, GPU at 260 MHz: **score 523**
  (vertex 561-575, texture 628-632, gouraud 509, blinn-phong 487, phong 393,
  cel 403 FPS). Later, with devfreq and the MIF vote of 0053: 1040 (492
  when MIF only followed the CPUs).
- **Job faults** (open, §9.2): every draw scene logs `js fault, js=0/1,
  status=DATA_INVALID_FAULT`, ~50-80/s (about 1 frame in 8); frames still
  finish. `clear` logs none. **`PANVK_DEBUG=sync` → 0 faults** (cube 493
  FPS against 733, ~30 % slower).
- **Setup:** `/etc/profile.d/s8-panvk.sh` (from `scripts/rootfs-files/`)
  exports `VK_ICD_FILENAMES`, `PAN_I_WANT_A_BROKEN_VULKAN_DRIVER=1` and
  `PANVK_DEBUG=sync`; `s8-desktop` sources it for the sway session. Without
  them Vulkan apps fall back to llvmpipe. Use GLES for everything (wlroots,
  browsers); Vulkan is for experiments.

## 6. Compositor (sway, wlroots 0.18)

Packages: `sway swaybg foot seatd wvkbd grim wlr-randr fonts-dejavu-core`
(no Xwayland). Session as root through **seatd** (no logind seat over ssh or
from a plain systemd unit):

```sh
LIBSEAT_BACKEND=seatd WLR_RENDERER=gles2 WLR_RENDER_DRM_DEVICE=/dev/dri/renderD128 sway
```

**Session files** (`scripts/rootfs-files/`, installed by `build-rootfs.sh`):

| File | Installed as | What |
|---|---|---|
| `s8-desktop` | `/usr/local/bin/` | env (seatd, GLES on renderD128 or pixman with `S8_RENDERER=pixman`, PanVK env) + `sway -c /etc/s8/sway.conf`. `WLR_DRM_DEVICES` stays unset, so a new KMS device (DP) is picked up automatically |
| `s8-sway.conf` | `/etc/s8/sway.conf` | panel scale 3, `DP-1` scale 1 to its right, touch mapped to the panel, tabbed layout, top bar 40 px |
| `s8-bar` | `/usr/local/bin/` | swaybar status (i3bar JSON + click events): tap **term** = new foot, tap **kbd** = toggle wvkbd (SIGRTMIN), battery % (`+` charging, `=` full), clock |
| `s8-desktop.service` | `/etc/systemd/system/` | sway on tty1, conflicts with getty@tty1 and restarts it on stop. A logind session (`PAMName=login`): before that, every root ssh login mounted a fresh `/run/user/0` over sway's sockets. Enabled by `build-rootfs.sh` |

Works: bar + foot + wvkbd, touch, wvkbd typing, the bar buttons (after the
s8-bar stdin fix), `systemctl stop` brings getty back, reboot straight into
the desktop. Screenshots: `XDG_RUNTIME_DIR=/run/user/0
WAYLAND_DISPLAY=wayland-1 grim x.png`. Harmless: `Failed to parse EDID`,
`Failed to connect to user bus` (swaybar tray). Not tested (2026-12-07):
a USB keyboard/mouse in the session, s8-displayd blanking while sway runs.
The session still runs as root; a non-root user is a later step.

**Measurements on simpledrm (2026-12-07, before the panel KMS driver 0040):**

- wlroots: KMS = card0 (simpledrm, 1440×2960@60), renderer GLES2 on
  renderD128 (GLES 3.1). The GBM allocator opened card0 (Mesa's dumb-buffer
  GBM backend) and allocated LINEAR XR24 scanout buffers; Panfrost imported
  them as dmabufs and rendered into them directly. The only copy was
  simpledrm's CPU damage copy in the kernel.
- foot running `top -d 0.2`, 10 s: **sway 2.6 % CPU with Panfrost against
  4.6 % with pixman**; foot ~20 % either way (CPU text). GPU at 260 MHz,
  **0 job faults**.
- **Firefox ESR 153**: WebRender (hardware) and WebGL on the Mali-G71. A
  scripted scroll (`window.scrollBy` every rAF) held **60 fps**, GPU at 260
  MHz, Firefox ~30 % CPU, but felt slow: **simpledrm's CPU copy** (about one
  core of kworker time, xrgb→argb + memcpy_toio) was the bottleneck, not the
  GPU. vkmark FIFO through sway: 19 fps on screen for a 1440×2955 window, 57
  fps for 720×1476.
- Since patches 0040-0041 the panel is a zero-copy KMS driver (`exynos8895`,
  connector DSI-1) and simpledrm is gone by default (HANDOFF-DISPLAY.md).

**What a KMS driver needs for wlroots + Panfrost** (used for the DP output,
patch 0042, HANDOFF-HDMI.md):

- Dumb buffers that the DPP can scan out (contiguous below 4 GiB, pitch =
  width × 4) and **PRIME export** of them (GEM DMA helpers give both).
  wlroots allocates on the KMS card through GBM and Panfrost renders into
  those buffers (it has its own MMU, so any dmabuf works).
- Reject framebuffers with modifiers other than LINEAR, or pitch ≠ width × 4,
  in atomic check, so wlroots falls back cleanly.
- Connector type DisplayPort, so the name is `DP-1` and matches
  `s8-sway.conf`.
- No Mesa change is needed for wlroots. Mesa's **kmsro** (EGL directly on a
  KMS card, e.g. `kmscube`) has `exynos` in its list but not `simpledrm`; a
  driver with another name needs a one-line Mesa change
  (`src/gallium/targets/dril/meson.build` kmsro list, see Mesa commit
  `cff7de4bb597e9`). Only matters for clients other than wlroots.

## 7. Power findings (2026-12-12, phone 1, kernel #66, panel)

Details in HANDOFF-CPU.md §8.3 (goals K4, K5, K9).

- **pd_g3d off when idle is worth ~0.02 W** (1.10 → 1.08 W, desktop
  stopped, done by hand with the vendor g3d_off steps). Panfrost's runtime
  suspend (mainline, 50 ms autosuspend) already powers the shader cores and
  L2 down. The domain + PLL cycle by hand worked: EMBEDDED_G3D STATUS
  0x001C0000 off, 0x0003000F on; CMU_G3D +0x140 PLL lock bit 29 clears and
  comes back; +0x148 already reads 0x10000001 while on; the GPU rendered
  afterwards.
- **GPU → MIF vote (0053): no clear gain from lowering it** on a 60 fps
  fullscreen page at 1440×2960 (GPU at 546 MHz): MIF capped at 1014 MHz kept
  60 fps at the same power within noise; at 676 MHz power rose
  (memory-bound). A bandwidth-driven MIF governor would be the real fix.
- **sway composites every frame** (3.2-3.8 s of GPU time per 10 s against
  15-21 s for Chromium, from Panfrost fdinfo with `profiling` = 1): no direct
  scanout, see HANDOFF-DISPLAY "Direct scanout".
- Recurring `js fault ... DATA_INVALID_FAULT` (once with a sched timeout)
  when Chromium starts and now and then while it draws; the page keeps
  running (GLES, not PanVK: see §9.2).
- The other unused domains (MFC, G2D, cam/ISP, DSP, VPU) are off since patch
  0048; iva/abox/vts since 0054-0055. `pd_ignore_unused` is gone from the
  command line; g3d and dpu0/1 stay undescribed, so genpd does not touch
  them.

## 8. Dead ends and lessons

- **Debian trixie Mesa 25.0.7 does not work** on this G71 (exact ID compare
  against 0x6000, the chip reports 0x60a0). Use Mesa ≥ 25.3 (§5).
- **`cmucal-sfr.c` register names for CMU_G3D are wrong**: it calls 0x120
  `PLL_CON0_PLL_G3D` (reads 0) and 0x100 a PLL_CON0; the real PLL_CON0 is
  +0x140 and CON2 +0x148, as in the pmucal `g3d_on`/`g3d_off` sequence.
  +0x100 is `MUX_CLKCMU_G3D_SWITCH_USER`.
- **Earlier guesses that turned out wrong**: S-Boot does not leave G3D off
  (every PMU domain is on); PLL_G3D is running at 260 MHz at boot; there is
  only one core group; the GPU is not IO-coherent.
- **Above 572 MHz is not possible through ACPM** (APM sets 625 mV filler
  for disabled levels, §3).
- **No CMU readback for g3d** (CMU_G3D is in pd_g3d; reading it with the
  domain off hangs the bus).
- **Programming PLL_G3D directly** (vendor `pll_g3d_rate_table` in
  `cmucal-node.c`) bypasses the APM, which then does not raise the G3D
  voltage: only safe at the lowest step. Not needed, ACPM works.
- **power_allocator for the GPU** was not used: no calibrated power
  coefficient for Panfrost (vendor 625 is kbase units).
- **PanVK without `PANVK_DEBUG=sync`** faults (§9.2); `-p fifo` does not help.
- **simpledrm** was the bottleneck for GPU desktop rendering (CPU copy, ~1
  core); replaced by the panel KMS driver (0040).
- **Lowering the GPU's MIF vote** saved nothing measurable (§7).
- Real-heat throttling test: the per-step log was lost to output buffering;
  log to a file or use `stdbuf`.

## 9. Open work

### 9.1 `pd_g3d` power domain and runtime PM (old G3c)

**Written 2026-12-12, untested (0066-0068, TESTPLAN-SLEEP.md part A).**
`samsung,exynos8895-pd-g3d` in `exynos-pm-domains.c`: pre-off saves CMU_G3D
+0x100/+0x140/+0x148; post-off clears the mux and PLL enable bits and writes
CON2 = 0x10000001 (vendor `g3d_off`); pre-on writes the saved values back with
the enable bits set (not the vendor's CON2 0x30000003: S-Boot's 0x10000001 is
what the GPU has always run with); post-on waits for the PLL lock bit
(warning only). The GPU node gets `power-domains = <&pd_g3d>`; Panfrost's
runtime PM (50 ms autosuspend) drives it. The 260 MHz OPP is `opp-suspend`,
so devfreq drops there before power-off and the 0053 MIF vote falls to
421 MHz (before, it stayed at the last burst's level while the GPU slept).
0067 stops the devfreq core from changing a suspended device's rate (IPA
lowering the GPU max would otherwise send ACPM g3d DVFS with the domain
off). Escape: `exynos_pm_domains.g3d_off=0` (always on) or the GPU's
`power/control` = `on`.

Notes from before:

Low priority (~0.02 W, §7). Part of the power list in HANDOFF-CPU.md §7.2
(P5) and §8.3 (K4).

- Mainline `samsung,exynos5433-pd` matches the CONFIGURATION/STATUS pattern
  (0x164840E0/E4), but the vendor G3D sequence also writes CMU_G3D around
  power up/down (`g3d_on`/`g3d_off` in
  `cal-if/exynos8895/pmucal_local_exynos8895.h`): 0x13800140 / 0x13800148 /
  0x13800100 before power on, reversed after power off. Either a pmdomain
  variant with these pre/post writes, or a minimal CMU_G3D clock driver
  whose mux/PLL enable is handled by genpd clocks.
- In the hand test (§7) the PLL lock bit cleared with the domain off and
  came back on power-on. BUCK6 follows `g3d_en`; the APM owns its voltage.
- Panfrost already supports runtime PM; autosuspend ~50 ms like vendor
  `gpu_runtime_pm_delay_time`.
- Config: `PM`, `PM_GENERIC_DOMAINS`, `EXYNOS_PM_DOMAINS` (the last is on in
  `config-dreamlte.sh` since the other domains).
- Once pd_g3d can be off, nothing may read CMU_G3D or GPU registers without
  checking STATUS (clk-acpm deliberately has no g3d readback).

### 9.2 PanVK job faults

Every PanVK draw scene logs `DATA_INVALID_FAULT` (js 0/1) about 1 frame in
8 unless `PANVK_DEBUG=sync`. Probably a race between submits (a descriptor
or buffer reused while the GPU still reads it), in PanVK on v6 or in
vkmark's headless backend. GLES under glmark2 and sway never faulted, so
the kernel side looked fine. But Chromium (not using PanVK, as far as
known) later produced occasional DATA_INVALID_FAULTs and once a sched
timeout (§7), so it may not be purely a PanVK problem. Next steps: Mesa main, a `deqp-vk` subset, and a Mesa issue
with the G71 tag; for Chromium, check which context faults (fdinfo) and
whether a newer Mesa fixes it.

### 9.3 Fused-core quirk

Needed only for a unit whose dead-core fuse is non-zero (check in §1).
Options: a Panfrost vendor quirk (`panfrost_compatible.vendor_quirk`) or a
new "core mask from nvmem/syscon" mechanism reading the chipid fuse; as a
first step, read the fuse once on that phone and hardcode the reduced mask
in a DT property. Apply the vendor reduction (0xb→3, 0xd/0x9/0x5→1 per
stack).

### 9.4 MFC v11 hardware video

| | Value (vendor DT/driver) |
|---|---|
| Block | MFC at **0x13CE0000** (size 0x10000), SPI 208, `ip_ver = <15>`, version register reads 0x1100 (`IS_MFCV11X`) |
| Power domain | `pd_mfc` (PMU PD list, `exynos8895-pm-domains.dtsi`). Described in mainline style since patch 0048 (turned off at late init, nothing uses it) |
| Clocks | `GATE_MFC` ("aclk_mfc") in CMU_MFC at 0x13C00000 (no mainline driver); bus frequency 89-667 MHz through the INT domain (ACPM devfreq), `clock_rate = 400 MHz` |
| IOMMU | two SysMMUs: 0x13C80000 (SPI 198/199, MFC0) and 0x13CA0000 (SPI 201/202, MFC1), gates `GATE_SMMU_MFCD0/1`; secure bases 0x13C90000/0x13CB0000 |
| Firmware | `mfc_fw.bin` via `request_firmware()` (stock: `/vendor/firmware/mfc_fw.bin`, from the official firmware's vendor/system image), max 1 MB. Plain load into a DMA buffer, `RISC_ON`. SMC calls only for DRM/secure playback |
| Decode | H.264 (+MVC), HEVC (Main, **Main10**, range ext. checks), VP8, VP9, MPEG-1/2/4, H.263, VC-1, DivX/XviD (FIMV1-4) |
| Encode | **H.264, HEVC, VP8, VP9**, MPEG-4, H.263; input NV12/NV21/YUV420 and RGB (ARGB32/RGB24/RGB565, converted in the MFC) |
| Size | up to UHD 3840×2160 (`MFC_UHD_RES`) |

**Mainline status:** `drivers/media/platform/samsung/s5p-mfc` (V4L2
stateful mem2mem codec) supports v5, v6, v7, v8 (Exynos5433), **v10**
(`samsung,mfc-v10`) and v12 (Tesla FSD). No v11. Comparing the vendor
`s5p_mfc_regs_v10.h` (used for v11) with mainline: the 8895 follows the
**v8+ layout** (e.g. `D_CPB_BUFFER_ADDR` 0xF5B0 = mainline `_V8`,
decoded/display address block moved +0x100 vs v6, same as mainline's v8
overrides in `s5p_mfc_init_regs_v6_plus()`); about 185 defines that exist on
both sides have the same offsets, the remaining differences are naming (v6
vs v8 names). So a **"v11" variant based on the v10 one** is realistic.

Steps (old V1-V3):

1. `mfc_drvdata_v11`: version 0x110 (or reuse the 0xA0 path with v11
   tweaks), buffer sizes from the vendor `s5p_mfc_buf_size_v6`/v11 tables,
   firmware name (e.g. `s5p-mfc-v11.fw` = the stock `mfc_fw.bin`),
   `num_clocks`.
2. Diff the command / host interface (`s5p_mfc_cmd*.c`, `s5p_mfc_opr*.c`)
   between vendor v11 and mainline v10: scratch buffer size formulas per
   codec, NAL queue (vendor-only, can be left out), 10-bit and VP9 encode
   registers.
3. Clocks: CMU_MFC gate (new CMU block in `clk-exynos8895.c`, at least
   `GATE_MFC` and the SysMMU gates). Relying on bootloader state +
   `clk_ignore_unused` no longer works: pd_mfc is powered off at late init
   since 0048, so the gates are lost; the MFC node must reference `pd_mfc`.
4. Power domain `pd_mfc`: node exists (0048); add `power-domains` to the MFC
   and SysMMU nodes.
5. **SysMMU**: mainline `exynos-iommu` supports SysMMU v1-v7 (v7 VM and
   non-VM layouts, Exynos850). Read `REG_MMU_VERSION` (0x034) of 0x13C80000
   (MFC PD on) to see the version; the vendor nodes also have a separate
   "secure" register window, which mainline does not touch. Alternatively
   start without the IOMMU using contiguous (CMA) buffers through
   `memory-region`s (the mainline MFC binding supports reserved memory; CMA
   is already on, 256 MB, for the display).
6. Config: `MEDIA_SUPPORT` (currently disabled with `-d` in
   `config-dreamlte.sh`), `MEDIA_PLATFORM_SUPPORT`, `V4L_MEM2MEM_DRIVERS`,
   `VIDEO_SAMSUNG_S5P_MFC`, `EXYNOS_IOMMU`, `CMA`, `DMA_CMA`.
7. Test decode with `v4l2-compliance` and GStreamer, then the encoders
   (H.264/HEVC/VP8/VP9).

**Firmware:** from the official firmware tarball (`scripts/fetch-stock-fw.sh`),
the `vendor`/`system` image holds `mfc_fw.bin`; take it with the same
tooling as the Wi-Fi blobs and never commit it (proprietary, like
`firmware/`).

**Userspace** for a stateful V4L2 codec: GStreamer `v4l2h264dec`,
`v4l2h265dec`, `v4l2vp9dec`, `v4l2h264enc`, `v4l2vp8enc` (gst-plugins-good
`video4linux2`); FFmpeg `h264_v4l2m2m` / `hevc_v4l2m2m` decoders and
encoders; `v4l2-ctl --list-devices` / `v4l2-compliance` for testing. VA-API
does not apply (no VA driver for V4L2 stateful codecs in Debian).

### 9.5 Other media blocks (lower priority)

| Block | Vendor | Mainline |
|---|---|---|
| G2D (2D blitter) | `samsung,s5p-fimg2d` at 0x13A30000, SPI 224, `pd_g2d`, 2 SysMMUs (`g2d1shot` driver) | exynos DRM G2D is for older versions; would need a new driver. Low value next to the GPU |
| Scaler (MSCL) | `samsung,exynos5-scaler` at 0x13B10000 (V4L2 m2m) | exynos DRM `exynos5433-scaler` (IPP) is related; check the version register |
| JPEG (SMFC) | `samsung,exynos8890-jpeg` at 0x13B00000 | s5p-jpeg supports up to Exynos5433; SMFC is a different IP |
| Camera ISP (FIMC-IS2) | huge, closed firmware | out of scope |

## 10. Reference

### Runtime commands

**Reading GPU/MFC registers with the power domain off hangs the bus (no
SError recovery): check the PD STATUS first, every time.** (Today pd_g3d is
always on, but pd_mfc is off since 0048.)

```sh
# Power domains: 0x16484000 + 0x20*n, STATUS at +4 (list in exynos8895-pm-domains.dtsi)
busybox devmem 0x164840E4 32   # G3D STATUS: on = 0x3000F (low nibble 0xF), off = 0x001C0000

# CMU_G3D (only with pd_g3d on)
busybox devmem 0x13800140 32   # PLL_CON0_PLL_G3D (bit 29 = lock)
busybox devmem 0x13800148 32   # PLL_CON2 (0x10000001 while on)
busybox devmem 0x13800100 32   # MUX_CLKCMU_G3D_SWITCH_USER

# GPU fuse / core mask (always safe): see "Fused-off shader cores"
busybox devmem 0x10000004 32; busybox devmem 0x1000A024 32; busybox devmem 0x1000903C 32

# Only with the G3D PD on and clocked (else the bus hangs!):
busybox devmem 0x13900000 32   # GPU_ID (0x60A00001)
busybox devmem 0x13900100 32   # SHADER_PRESENT_LO (0x17771777)
busybox devmem 0x13900104 32   # SHADER_PRESENT_HI
busybox devmem 0x13900120 32   # L2_PRESENT_LO (0x1 = one core group)
busybox devmem 0x13900300 32   # COHERENCY_FEATURES (0x0)

# MFC SysMMU version (only with the MFC PD on)
busybox devmem 0x13C80034 32   # REG_MMU_VERSION
```

GPU state and devfreq:

```sh
dmesg | grep -i -E "panfrost|mali|devfreq|js fault"
ls -l /dev/dri/; cat /sys/kernel/debug/dri/*/name
EGL_PLATFORM=surfaceless eglinfo -B          # Mali-G71 MC20 (Panfrost), GLES 3.1
G=/sys/class/devfreq/13900000.gpu
cat $G/available_frequencies $G/governor $G/cur_freq $G/trans_stat
pll() { v=$(busybox devmem 0x13800140 32); m=$(( (v>>16)&0x3ff )); p=$(( (v>>8)&0x3f )); s=$(( v&7 )); echo "$v -> $(( 26*m/(p<<s) )) MHz"; }
echo userspace > $G/governor
for f in 260000000 338000000 385000000 455000000 546000000; do
  echo $f > $G/userspace/set_freq; sleep 0.2; echo "$f: $(cat $G/cur_freq) PLL $(pll)"
  glmark2-es2-drm --off-screen -b build:duration=3 | grep FPS
done
echo simple_ondemand > $G/governor
```

`glmark2-es2-drm --off-screen` may pick a KMS/swrast device: check its
renderer line. GPU time per client: Panfrost fdinfo with `profiling` = 1.
BUCK6 voltage: `patches/debug/0038` debugfs (§2).

### Vendor and mainline source map

| Topic | File |
|---|---|
| GPU DT | `vendor-kernel/arch/arm64/boot/dts/exynos/exynos8895.dtsi` `mali@13900000` (~L778), thermal GPU zone (~L4583, ~L4790) |
| GPU platform | `vendor-kernel/drivers/gpu/arm/b_r16p0/platform/exynos/` (`mali_kbase_platform.c` core mask, `gpu_control.c`, DVFS), `drivers/gpu/arm/tMIx/r9p0/platform/exynos/gpu_exynos8895.c` (clock via `cal_dfs_*`, PD status) |
| G3D power sequence | `vendor-kernel/drivers/soc/samsung/cal-if/exynos8895/pmucal_local_exynos8895.h` (`g3d_on`, `g3d_off`), `cmucal-sfr.c` (CMU_G3D registers, names partly wrong, §8), `cmucal-node.c` (`pll_g3d_rate_table`) |
| ECT | vendor `drivers/soc/samsung/ect_parser.c`; `scripts/ect-parse.py` |
| MFC | `vendor-kernel/drivers/media/platform/exynos/mfc/` (`s5p_mfc_regs_v10.h`, `s5p_mfc_common.h`, `s5p_mfc_buf.c` firmware load), DT `mfc0@13CE0000` (~L3758), SysMMUs (~L3871) |
| Mainline GPU | `linux/drivers/gpu/drm/panfrost/` (`panfrost_gpu.c` model table + core group logic, `panfrost_drv.c` compatibles/vendor quirks), `Documentation/devicetree/bindings/gpu/arm,mali-bifrost.yaml` |
| Mainline MFC | `linux/drivers/media/platform/samsung/s5p-mfc/` (`s5p_mfc.c` variants, `s5p_mfc_opr_v6.c`, `regs-mfc-v8.h`, `regs-mfc-v10.h`) |
| Mainline IOMMU | `linux/drivers/iommu/exynos-iommu.c` (v7 layouts) |
| Mesa | `docs/drivers/panfrost.rst`, `src/panfrost/model/pan_model.c`, `src/panfrost/vulkan/panvk_physical_device.c`, `src/gallium/targets/dril/meson.build` (kmsro list) |
