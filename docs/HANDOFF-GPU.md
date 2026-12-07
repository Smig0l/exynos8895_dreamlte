# Handoff: Galaxy S8 (dreamlte) mainline — GPU (Mali-G71 MP20), 3D, Mesa/Vulkan, hardware video

Study file (2026-12-07). Nothing here is implemented yet. It records what
the hardware is, what the vendor kernel does, what mainline Linux (7.4-rc5,
`linux/` @ d14d00a5fea1) and Mesa (main, 2026-12-07) already support, and
the work list. Written from sources only: the "runtime checks" in §7 have
to be run on the phone before code is written against them.

Read [HANDOFF-CPU.md](HANDOFF-CPU.md) first: GPU frequency goes through
the same ACPM firmware interface as CPU frequency, so that work is shared.

## 1. Where we are today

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
