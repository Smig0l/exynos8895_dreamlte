# Handoff: Galaxy S8 (dreamlte) mainline — CPU clocks, DVFS, idle, thermal, scheduling, PM

Reference notes for the CPU and power side of the Exynos 8895: how it works
now, the hardware and firmware facts behind it, the measurements, what failed
and why, and the plan for what is still open. Organised by topic; dates and
kernel build numbers are kept only where a result depends on them.

Sources: `vendor-kernel/` (Samsung 4.4, lineage-20.0, fetched with
`scripts/fetch-sources.sh --with-vendor`) and `linux/` (mainline 7.4-rc5 @
d14d00a5fea1). All runtime facts were read on the phone with `busybox devmem`
and sysfs. The vendor-source study was written first; where it and the phone
disagreed, only the measured fact is kept here.

**CPU numbering (read first).** Linux's logical CPU numbers are not the DT
labels. The boot CPU (A53, MPIDR 0x100) is cpu0, the rest follow DT order,
which lists the M2 cores first:

| | DT labels | Logical CPUs | MPIDR | cpufreq policy | `CPU part` |
|---|---|---|---|---|---|
| little, 4× Cortex-A53 | `cpu0`-`cpu3` | **cpu0, 5, 6, 7** | 0x100-0x103 | policy0 | 0xd03 |
| big, 4× Mongoose M2 | `cpu4`-`cpu7` | **cpu1-4** | 0x0-0x3 | policy1 | 0x001 |

Use cpu1 (not cpu4) for big-core `taskset` tests. DT phandles such as `&cpu4`
below mean DT nodes. The vendor names the clusters the other way round from
the cpu-map: **vendor CPUCL0 / "MNGS" = big**, **CPUCL1 / "APOLLO" = little**.
The PMU's "physical CPU" number is MPIDR aff1 << 2 | aff0 (0-3 big, 4-7
little).

## 1. Status

| Area | State | Patches |
|---|---|---|
| CPU DVFS through APM/ACPM | ✅ little 455-1690 MHz, big 741-2314 MHz, schedutil | 0027-0030 |
| EAS | ✅ capacities M2 1024 / A53 601, energy model | 0032 |
| TMU + thermal zones | ✅ 13 probes, step_wise CPU throttling, critical power off 110/115 °C | 0031, 0033 |
| CPU idle (core power down) | ✅ on from boot, short soaks pass; long run open | 0034, 0035 |
| Power domains of unused blocks | ✅ 12 domains off at boot | 0048, 0054, 0055 |
| MIF devfreq (421-1794 MHz) | ✅ follows the CPUs (ECT MINLOCK) and the GPU (vendor table), rate limited | 0049-0053, 0056, 0057 |
| GPU devfreq / throttling | ✅ (HANDOFF-GPU.md) | 0036-0038 |
| Battery/charger thermistors | ✅ AP ADC, charging paused outside 0-50 °C | 0058-0060 |
| Big-cluster power down (CPD) | ❌ tried, hangs; patches dropped (§9) | — |
| System idle (SICD), s2idle, suspend-to-RAM | ❌ (§10) | — |
| CPU hotplug | ⚠️ `online=0` works, `online=1` fails (§6) | — |
| INT / DISP bus DVFS, clock gating | ❌ INT follows MIF inside the APM | — |

Open items:

1. **Idle long run (K2)**: hours, overnight idle with Wi-Fi up, and the docked
   (DP) case where every hard freeze so far happened. If it freezes, drop
   `exynos8895_cpupm.idle=1` from the cmdline. Working ramoops first would make a
   freeze leave a log (README "Next goals" 1).
2. **MIF devfreq long run** (switching with the kiosk, 4K30).
3. **Big-cluster power down (K3)**: first apply the PMU part of the vendor's
   `pmucal_lpm_init` (§9.3), then retry.
4. **What the DP output costs (K10)**: TV on/off back to back.
5. **Thermal**: TMU interrupts instead of polling, the hardware trip, IPA (K6).
6. **Suspend**: s2idle written (0069-0072, untested, TESTPLAN-SLEEP.md), then
   SICD / suspend-to-RAM (K7).
7. **Direct scanout** (K9): needs DECON source crop.
8. CPU hotplug `online=1`; INT/DISP DVFS; clock gating (K8); GPU domain (K4,
   written 0066-0068, untested).
9. Not chased: Panfrost `js fault ... DATA_INVALID_FAULT` (once a sched
   timeout) when Chromium starts and now and then while it draws (the page
   keeps running); two gpiolib WARNs (`gpiochip_get_direction`) at boot.

## 2. ACPM, mailbox and CPU DVFS

### 2.1 How it works

Every DVFS domain is changed by the **APM**, a Cortex-M core in the PMU block
running Samsung's **ACPM** firmware. Linux sends "set rate X kHz on domain
N"; the APM relocks the PLL, sets the buck voltage over SPEEDY (it owns the
S2MPS17 bucks) and applies the ASV margins. No PLL or PMIC code in Linux.
Mainline stack: ACPM IPC (8895 variant) + mailbox + clk-acpm + OPP tables +
cpufreq-dt + schedutil, the same model as gs101.

Vendor path: `cal_dfs_set_rate()` → `IS_ACPM_VCLK(id)` →
`exynos_acpm_set_rate()` (`cal-if/{cal-if.c,acpm_dvfs.c}`). Message on
channel 0:

```
cmd[0] = domain index     // 0 mif, 1 int, 2 cpucl0 (big), 3 cpucl1 (little), 4 g3d,
                          // 5 intcam, 6 cam, 7 disp, 8 g3dm (dvs), 9 cp
         | seq << 16      // 6-bit sequence number, bits [21:16]
cmd[1] = rate in kHz
cmd[2] = 0 FREQ_REQ | 1 FREQ_GET | 2 MARGIN_REQ | 3 COLDTEMP_REQ | 4 POLICY_REQ ...
cmd[3] = 0 (mainline puts a ms timestamp here: harmless, tested)
```

Vendor DVFS ids: `ACPM_DVFS_CPUCL0` 0x0B040002 (big), `ACPM_DVFS_CPUCL1`
0x0B040003 (little). The reply echoes the rate in cmd[1]. **FREQ_GET always
returns 0** (before and after the plugin attach; the framework answers on ch 0
even with no DVFS plugin). The vendor never uses it: `cal_dfs_get_rate()`
reads the CMU (`vclk_recalc_rate`). So rates are read back from the CMU (2.5).
Never request rates outside the fvmap/vendor tables: the APM looks the level up
in its own table, behaviour for unknown rates is not known.

### 2.2 Hardware

| Block | Address | Notes |
|---|---|---|
| AP2APM mailbox | 0x16440000, SPI 39 | `exynos850-mbox` layout: INTGR0 0x08 (AP→APM doorbell `(1 << ch) << 16`), INTCR1 0x20, INTMR1 0x24, INTSR1 0x28 (APM answer sets bit ch). Clock in CMU_APM (0x16400000), no mainline driver → `pclk` optional |
| APM SRAM | 0x16500000, 0xB400 bytes | `initdata` at +0x2850 |
| PMU (APM reset/config) | 0x16488000 | `EXYNOS_PMU_CORTEX_APM_CONFIGURATION` |

The ACPM framework image is loaded into SRAM by the bootloader. All queues
were at 0/0 after boot: S-Boot never uses the IPC.

`initdata` @ SRAM+0x2850 (`struct acpm_framework`), read on the phone:
plugins 0x22F8 (@0x00), num_plugins 6 (@0x04), ipc_channels 0x2058 (@0x08),
num_ipc_channels 9 (@0x0C), pid_framework @0x10, pid_max @0x14, **ipc_ap_max 7
(@0x18 = mainline `num_chans`)**, ipc_max 10, irq_max 0x17, log_buf 0x2CD8..,
ipc_base 0x28D0, total_size 0x8450, fw_size 0x2850.

Channels: 72-byte `struct ipc_channel` = mainline `acpm_chan_shmem` layout
(id, field, owner, type, rx_rear @0x10, rx_front, rx_base, rx indirection
buffer ×3, tx_rear @0x28, tx_front, tx_base, q_len @0x34, q_elem_size @0x38,
credit, mbox_addr, ap_poll @0x44; gs101's "reserved" words are field/owner/
type, the indirection buffer and credit/mbox_addr). The AP uses the APM's
`rx_*` as its TX queue, as mainline does.

| ch | type | qlen×mlen | ap_poll | Vendor user |
|---|---|---|---|---|
| 0 | 1 queue | 7×16 | 1 | `clock` node → cal-if → **all DVFS set_rate** (CPU and others) |
| 1 | 1 queue | 3×16 | 1 | devfreq (MIF/INT constraint tables) |
| 2 | 1 queue | 3×16 | 1 | S2MPS17 PMIC over SPEEDY (= mainline `exynos-acpm-pmic`) |
| 3 | 2 buffer | 1×16 | 0 | ? |
| 4 | 1 queue | 3×16 | 1 | `acpm` core: plugin attach/detach |
| 5 | 2 buffer | 1×16 | 0 | `acpm_dvfs`: MIF notification from the APM (callback only) |
| 6 | 2 buffer | 1×16 | 0 | ? |

Requests go on polled queues, so mainline's polling-only transport is enough.
Type-2 channels with qlen 1 cannot carry AP→APM requests: `(front+1) % 1 ==
rear` always reads as full. (The original study assumed channel 5 for DVFS:
wrong.)

Mainline comparison (what made the port small): mailbox = `exynos850-mbox`
layout (gs101 uses INTGR1 0x40); initdata 0xa000 on gs101 vs 0x2850; same
top-level and per-channel layout; same seq bits; same DVFS message.

### 2.3 The DVFS plugin is not resident: Linux loads it

Plugin table (`struct plugin`, 44 bytes: id, base_addr, acpm_ops, plugin_ops,
extern_func_mask, timer{period, multiplier}, is_attached (u8, padded), size,
stay_attached (u8, padded), fw_name):

| id | base | attached | stay | size | fw_name |
|---|---|---|---|---|---|
| 0, 1, 4, 5 | resident | 1 | 1 | — | — |
| 2 | 0x3801 | **1** | **0** | 0x5C00 | — (boot-time plugin in the shared slot) |
| 3 | 0x3801 | **0** | **1** | 0x5C00 | SRAM+0x1ED9 = `"exynos8895_acpm_dvfs.fw"` |

Vendor `plugins_init()` (`acpm.c`, `fs_initcall_sync`), in table order:
detach plugin 2 on ch 4, then `request_firmware(fw_name)` for plugin 3, copy
it to SRAM + (base_addr & ~1) = **0x3800**, attach on ch 4; then
`fvmap_init()` for the plugin whose name contains "dvfs". The 8895 DT has no
`dynamic-plugins` node, yet the plugin is still loaded this way.

The firmware is **not** on the stock SYSTEM/vendor partition; it ships in the
kernel source: `vendor-kernel/firmware/exynos8895_acpm_dvfs.fw.ihex`
(`objcopy -I ihex -O binary` → 23552 bytes = 0x5C00, md5
6b9c7bb8f0eff924d71a151d1562ea31). It must be **built in**
(`CONFIG_EXTRA_FIRMWARE`) because ACPM probes before the rootfs.

Attach/detach message on ch 4: `cmd[0] = (1<<25 attach | 1<<24 detach) | id
<< 26 | seq << 16`, cmd[1..3] = 0. The reply echoes the bits: detach 2 →
`0x09010000`, attach 3 → `0x0E020000`.

### 2.4 Implementation (patches 0027-0030)

| Patch | What |
|---|---|
| 0027 mailbox | `samsung,exynos8895-mbox`: Exynos850 register layout, `pclk` optional |
| 0028 ACPM | `samsung,exynos8895-acpm-ipc` (initdata 0x2850, clk device `exynos8895-acpm-clk`). Plugin loader: request every "not attached, stay" plugin's file first (name read from SRAM), then detach the "attached, not stay" plugins on ch 4, copy into the slot, attach. A missing file leaves boot plugin 2 attached (CPUs stay at the S-Boot clocks, system boots). A static flag stops a re-probe from reloading. Logs `plugin 3: loading exynos8895_acpm_dvfs.fw (23552 bytes at 0x3800)`, `plugin 2 detached (reply 0x09010000)`, `plugin 3 attached (reply 0x0e020000)` |
| 0029 clk-acpm | 10 domains on ch 0 + `dt-bindings/clock/samsung,exynos8895-acpm.h` (`EXYNOS8895_CLK_ACPM_DVFS_CPUCL0` 2 = big, `..._CPUCL1` 3 = little, index = domain order). `recalc_rate` for CPUCL0/1 reads the CMU (2.5); other domains and the switch-mux case return the last rate set. `CLK_GET_RATE_NOCACHE` |
| 0030 DT | mailbox@16440000 (SPI 39), sram@16500000 (0xb400), `firmware/power-management`, `clocks` + `operating-points-v2` on all CPUs, OPP tables with the fvmap voltages (§3), `clock-latency-ns` 500000 (as gs101; not measured) |

Config: `MAILBOX EXYNOS_MBOX EXYNOS_ACPM_PROTOCOL EXYNOS_ACPM_CLK CPU_FREQ
CPU_FREQ_STAT CPUFREQ_DT` + governors (schedutil default; performance,
powersave, userspace, ondemand), `PM_OPP ENERGY_MODEL`,
`EXTRA_FIRMWARE="exynos8895_acpm_dvfs.fw"` from `out/firmware/`.
`build-all.sh` makes that file from the vendor ihex (md5-checked) and needs
`fetch-sources.sh --with-vendor`. **After a config script change, move
`linux/out/.config` aside** (build-all only runs the config script when it is
missing).

### 2.5 CPU clock readback and boot clocks

`PLL_CON0` at offset 0x0120 of each cluster CMU: P = bits [13:8], M = bits
[25:16], S = bits [2:0], ENABLE bit 31, STABLE (lock) bit 29;
FOUT = M × 26 MHz / (P × 2^S). `MUX_CLK_CPUCLx_PLL` at CMU+0x1000 must be 0
(= PLL; otherwise the cluster runs from the switch clock), `DIV_CLK_CPUCLx_CPU`
at 0x180c / 0x1814. Source: `cal-if/exynos8895/cmucal-sfr.c`, `cmucal-node.c`.

| Cluster | CMU | PLL | Boot PLL_CON0 | Boot rate (fvmap init level) |
|---|---|---|---|---|
| big (CPUCL0) | 0x16800000 | PLL_CPUCL0 (pll_1050x) | 0xA1EC0312 = 492/3/2 | **1066 MHz** (lv 14) |
| little (CPUCL1) | 0x16900000 | PLL_CPUCL1 (pll_1051x) | 0xA0F30311 = 243/3/1 | **1053 MHz** (lv 6) |

Without DVFS the big cluster runs at 46 % of 2314 MHz.

Mainline `clk-exynos8895.c` covers only CMU_TOP, PERIS, PERIC0/1, FSYS0/1: no
CMU_CPUCL0/1, G3D, MIF, MFC, DPU. CMU_TOP exposes only the
`*_CPUCL0_SWITCH` / `*_CPUCL1_SWITCH` clocks (safe parent while a cluster PLL
relocks).

### 2.6 Verified results

- Manual test before the driver: little 1248000 → PLL 0xA0900310 = 1248 MHz;
  big 1469000 → 0xA1530311 = 1469 MHz; back to 1053/1066 MHz. The APM answers
  well within 100 ms.
- Kernel: two policies, `cpuinfo_transition_latency` 500000. Userspace
  governor: little 455/832/1248/1456 and big 741/1066/1469/1703 MHz match in
  `scaling_cur_freq`, `cpuinfo_cur_freq`, debugfs `clk_rate` and the decoded
  PLL_CON0.
- schedutil: idle little 455-949 / big 741-1170 MHz; one busy loop per cluster
  → little 1456, big 1703 within 1 s, back down after.
- A shell loop on a big core: 4.52 s at 741 MHz, 1.97 s at 1703 MHz (×2.29,
  clock ratio ×2.30), 1.41 s at 2314 MHz: the CPU really runs at those clocks.
- Turbo/boost (before thermal existed, big 1807-2314 and little 1690 were
  `turbo-mode` OPPs): turning `cpufreq/boost` off left `scaling_max_freq` /
  `cpuinfo_max_freq` showing the boost values while the governor still stopped
  at 1703 MHz (sysfs only). Since patch 0033 the turbo flags are gone, the full
  range is used by default and there is no `boost` file. Worth knowing if
  turbo OPPs come back (BIGTURBO, §3).

## 3. fvmap, OPP tables, voltages

Voltages are not in the vendor DT: they come from the chip's ASV group, in the
ECT (§12.3) and in the APM's **fvmap**. S-Boot (or boot plugin 2) has already
written the fvmap at **SRAM + 0x9400** (= 0x3800 + 0x5C00, where the vendor's
`fvmap_init()` looks; `cal-if/fvmap.c`). `struct fvmap_header` is 24 bytes per
domain; `o_ratevolt` points to {kHz, µV} pairs (`struct rate_volt`). Values of
**this** phone (init level in bold):

| Domain (id) | levels kHz:µV |
|---|---|
| big cpucl0 (2) | 2808000:1225000 2704000:1181250 2652000:1150000 2574000:1106250 2496000:1056250 2314000:981250 2158000:925000 2002000:881250 1937000:862500 1807000:825000 1703000:793750 1469000:743750 1261000:712500 1170000:693750 **1066000:675000** 962000:662500 858000:650000 741000:631250 |
| little cpucl1 (3) | 2002000:1137500 1898000:1137500 1794000:1137500 1690000:1062500 1456000:937500 1248000:831250 **1053000:775000** 949000:743750 832000:712500 715000:675000 598000:643750 455000:618750 |
| mif (0) | 2093000:0 2002000:0 **1794000:750000** 1540000:700000 1352000:668750 1014000:625000 845000:593750 676000:581250 546000:575000 421000:575000 286000:575000 208000:575000 |
| int (1) | 667000:762500 533000:743750 **400000:631250** 333000:612500 267000:587500 178000:575000 107000:575000 |
| g3d (4) | 839000:625000 764000:625000 683000:625000 572000:737500 546000:712500 455000:706250 385000:706250 338000:706250 **260000:706250** |
| intcam (5) | 690000:806250 680000:681250 670000:631250 **640000:575000** |
| cam (6) | 690000:781250 680000:781250 670000:743750 660000:681250 650000:681250 640000:575000 **630000:575000** |
| disp (7) | 630000:737500 **533000:700000** 356000:625000 214000:581250 134000:575000 |
| g3dm (8) | same rates as g3d, 718750-731250 µV, init 260000 |
| cp (9) | 1500000:837500 **1066000:725000** 800000:725000 |

The APM sets the real voltage; the OPP voltages only feed the energy model.
Notes: little 1794-2002 MHz all sit at 1137.5 mV (not usable); g3d 683-839 MHz
at 625 mV look unfilled; MIF 2093/2002 show 0 µV (not used).

Vendor frequency tables (`exynos8895.dtsi`, `cpufreq` + `cpufreq-ufc`), used
for the OPP tables:

- Little, kHz: 1690000 1456000 1248000 1053000 949000 832000 715000 598000
  455000. CAL also lists 1794/1898/2002 MHz, but the user max-limit table caps
  the little cluster at **1690 MHz**; min 455 MHz.
- Big, kHz: 2314000 2158000 2002000 1937000 1807000 1703000 1469000 1261000
  1170000 1066000 962000 858000 741000. Max 2314 MHz with all cores. The CAL /
  MIF table goes to 2808 MHz; the vendor `exynos-acme` reads a `BIGTURBO` table
  from the ECT that allows a higher clock when only 1-2 big cores are online.
  Not done (turbo OPPs later, once the ECT values are read).
- The vendor DT has a per-frequency `current = <...>` list per CPU (µA per
  core, same order, 9 entries little / 13 big): used for the energy model (§4).

## 4. Scheduler: EAS (patch 0032)

Vendor: Samsung HMP (`CONFIG_SCHED_HMP`, up/down thresholds 524/214),
`schedtune` boost tables, `interactive` / `blu_active` governors, a user
cpufreq QoS driver (`exynos-ufc`). None of that is upstream or wanted.
Mainline: EAS with schedutil (needs asymmetric capacities, energy model,
schedutil, `SCHED_MC` (defconfig); frequency invariance via cpufreq's
`arch_set_freq_scale`, no AMUs on these cores).

`capacity-dmips-mhz` (vendor gives none): static CoreMark (eembc/coremark,
`-O2 -static`) pinned to cpu5 (A53) and cpu2 (M2), userspace governor:

| Clocks | A53 it/s | per MHz | M2 it/s | per MHz |
|---|---|---|---|---|
| 1053 / 1066 MHz | 3488 | 3.31 | 5989 | 5.62 |
| 1456 / 1703 MHz | 4820 | 3.31 | 9653 | 5.67 |

A53 = 0.587 of an M2 per MHz → **M2 1024, A53 601**. Cross-checks: shell loop
0.54, gzip -6 0.71 (partly memory-bound). Capacities: big 1024 at 2314 MHz,
little 601 × 1690/2314 ≈ 439 (sysfs shows 438).

`dynamic-power-coefficient`: P = I × V from the vendor `current` lists and the
fvmap voltages, least-squares fit of P = C × f × V² (relative error): **A53 24,
M2 131** µW/MHz/V². Per-OPP C ranges 21.5-33.5 (A53) and 122-157 (M2): the
vendor currents rise faster at the top than this chip's voltages. At about
equal capacity (A53 1456 MHz vs M2 858 MHz, both ≈ 380) the A53 uses 38 mW and
the M2 45 mW.

Verified: `sched_energy_aware` = 1; energy model perf domains cpu0 (0,5-7) and
cpu1 (1-4), none inefficient; little 1690 MHz = 45.7 mW, big 2314 MHz = 291.7
mW per core. A light periodic unpinned task ran on little cores in 40 of 40
samples; a busy loop moved to a big core. Without EAS but with capacities the
scheduler would still do misfit migration.

## 5. TMU and thermal (patches 0031, 0033)

### 5.1 Hardware

Two TMU instances; the AP owns them directly (plain MMIO, no ACPM call; gs101
reaches its TMU through ACPM `acpm-tmu.c`, the 8895 does not). Mainline
`exynos_tmu.c` handles single-probe Exynos7/5433 only, so 0031 is a new
multi-probe driver (`EXYNOS8895_THERMAL`). The vendor also has
`earlytmu@10080000`, which only enables the TMU early.

| | TMU_TOP 0x10080000 (SPI 451) | TMU_SUB 0x10084000 (SPI 452) |
|---|---|---|
| CONTROL1 NUM_PROBE (0x24) | 5 → **6 probes** | 6 → **7 probes** |
| TRIMINFO0 | 0x0082970B | 0x0082A516 |
| bit 23 (calib type) | 1 = two-point | 1 = two-point |
| error1 (25 °C) / error2 (85 °C) | 267-270 / 331 | 278-279 / 338-339 |
| CONTROL (0x20) | 0x403 (core on, slope 4, vref 0, trip mode 0, THERM_TRIP_EN 0) | 0x403 |
| AVG_CON (0x38) | 0x00010000 (TRIMINFO2 avg_sel = 1) | 0x00010016 (avg 4 + DEM) |
| Threshold regs 0x50-0x6c | set by S-Boot (0x14F-0x177) | same |
| INTEN | 0 | 0 |

Other values seen: STATUS 0x0003F0B0; CURRENT_TEMP 0x40=0x00022310
0x44=0x0446210F 0x48=0x00000110 (TOP); 0x10084040 = 0x0002391B. Raw codes
≈ 0x10F-0x123.

Register map (vendor `exynos_tmu.c`, `exynos8895_*`): TRIMINFO 0x0 + 4×probe,
CONTROL 0x20, CONTROL1 0x24, STATUS 0x28, COUNTER_VALUE0/1 0x30/0x34, AVG_CON
0x38, CURRENT_TEMP 0x40 (probes 0-1, bits 0-8 and 9-17) / 0x44 (probes 2-4) /
0x48 (probes 5-7), 9-bit codes; thresholds RISE 0x50-0x5c / FALL 0x60-0x6c (8
levels); INTEN0 0x110 (+0x10 per probe, probes ≥ 5 at 0x310), INTPEND 0x118 /
0x318; EMUL_CON 0x160. Vendor sensor `TEM1002X`, defaults efuse 55, points 25 /
85 °C, `noise_cancel_mode 4`.

S-Boot's vref and slope match the vendor `exynos8895_tmu_control()` values from
the fuses; only the noise-cancel trip mode, interrupts and the hardware trip are
off. So **the driver only reads**: it turns the core on (vref/slope from the
fuses) only if CONTROL bit 0 is 0.

Conversion: T = 25 + (code − error1) × 60 / (error2 − error1) °C with the
probe's own TRIMINFO. Fallbacks: error1 = 0 → 55, one-point; error2 ≤ error1 →
one-point. One sensor per probe (`#thermal-sensor-cells = <1>`); probes
without a zone are skipped. Boot log: `probe N: trim e1/e2, code C = T mC` per
probe, then `6 probes, two-point trimming, 6 thermal zones` (TOP) and `7
probes ... 3 thermal zones` (SUB).

### 5.2 Zones

| Zone | Sensor | Passive (hyst 5 °C) | Critical | Cools |
|---|---|---|---|---|
| big0 | TOP probe 0 | 83 °C (vendor) | 110 °C | big (`&cpu4` → policy1) |
| big1-big4 | TOP probes 2-5 | 103 °C | 115 °C | big |
| little | TOP probe 1 | 86 °C | 110 °C | little (`&cpu0` → policy0) |
| gpu | SUB probe 0 | 88 °C (0038) | 110 °C | GPU devfreq 546-455-385-338-260 MHz |
| isp0, isp1 | SUB probes 1, 2 | — | 110 °C | — |

SUB probes 3-6 have no zone (unknown use). Governor step_wise; zones polled
1 s, 100 ms while throttling. Cooling devices `cpufreq-cpu0` (9 states),
`cpufreq-cpu1` (13 states). Config: `THERMAL THERMAL_OF CPU_THERMAL
CPU_FREQ_THERMAL THERMAL_GOV_STEP_WISE THERMAL_EMULATION EXYNOS8895_THERMAL`;
`EXYNOS_THERMAL`, `EXYNOS_ACPM_THERMAL`, `THERMAL_GOV_POWER_ALLOCATOR` off.

Vendor zones: MNGS (big) probes mask 61 (0,2,3,4,5) in "balance" mode, APOLLO
(little) probe 1, GPU SUB probe 0, ISP SUB probes 1,2 ("max"). Vendor trips:
big passive 83 °C, hot 115 °C; little active steps 76/81/86/91/96/101 °C, hot
115 °C; GPU passive 88 °C. Governor `power_allocator`, sustainable power 2000
mW. Big-core hotplug-out at 96 °C, in at 91 °C (`hotplug_out_threshold`); on
mainline thermal caps frequency instead. Vendor hardware trip: THERM_TRIP_EN
with the 115 °C "hot" trip in rising level 7, per probe. "balance" subtracts
20 °C from every big probe except 0 before taking the max: hence 103 °C on
big1-4.

### 5.3 Measured

- Idle: all zones 40-42 °C (docked, charging, 37.6-39.8 °C at boot). On the
  kiosk phone the TMU reads **60-69 °C at boot**.
- `emul_temp` 90 °C on big0 → cooling state 1 (max 2158 MHz) within 0.5 s,
  back to 2314 MHz on `emul_temp` 0. Little at 90 °C → 1456 MHz. big2 at
  105 °C throttles big. One step only: step_wise adds a state only while the
  temperature rises, and an emulated value is flat. Never emulate ≥ 110000
  (critical trip → power off).
- **4 busy loops on the big cores at 2314 MHz**: 40 → 100 °C on the core
  probes in 20 s. **big1-4 read ~20 °C above big0** (101 vs 79 °C), which
  confirms the vendor "balance" offset: the 103 °C trip fires first, big0 stays
  ~80 °C. Over 3 min it settled at **2002-2158 MHz** (states 1-2), core probes
  93-98 °C, peak 105 °C, no critical trip (docked, no case). 54 °C 15 s after
  the load stopped.

Open: threshold interrupts, the hardware trip.

### 5.4 Power allocator on big0 (K6, patch 0062)

The vendor runs IPA on the big zone (switch on 55 °C, control 83 °C,
sustainable power 2000 mW, big cluster only) and on the GPU zone (78/88 °C).
Here one zone, big0, gets it, with three power actors on its 83 °C trip:
the big cluster, the little cluster and the GPU, so one budget covers the
die. Switch-on trip 70 °C (passive, no cooling map). The other zones keep
step_wise as a backstop (little 86, GPU 88, big1-4 103 °C).

- GPU energy model: `dynamic-power-coefficient = <625>` (vendor
  `gpu_power_coeff`); Panfrost registers it through
  `devfreq_cooling_em_register()`. CPU models from §4.
- Scale: these coefficients (fitted to the vendor's current tables) give
  big 292 mW/core at 2314 MHz, little 46 mW at 1690 MHz, GPU 173 mW at
  546 MHz: lower than the power measured at the battery, so
  `sustainable-power` is in those units. 500 is a first guess; the PID
  constants are estimated from it (k_po = sustainable / 13 °C per °C).
- Governor: step_wise stays the kernel default, because a zone whose
  passive trip has a non-power actor fails to bind under IPA (e.g. a future
  charger map). udev (`90-s8-thermal.rules`) sets `policy` of
  `big0-thermal` to `power_allocator`. With step_wise the 83 °C trip now
  throttles all three actors.
- Config: `THERMAL_GOV_POWER_ALLOCATOR DEVFREQ_THERMAL ENERGY_MODEL`.
- Tuning in `/sys/class/thermal/thermal_zoneN/`: `sustainable_power`,
  `k_po`, `k_pu`, `k_i`, `integral_cutoff`. Test: docs/TESTPLAN-DOCKED.md §3.
  Writing `sustainable_power` re-estimates the PID constants (1200: k_po
  94, k_pu 189, k_i 18; 500: 39, 78, 7).

**Tuned (phone 2, kernel #82, kiosk on the TV, 2026-12-14)**: 5-minute
blocks alternating IPA and step_wise, charger held off, logged every 2 s.
With 0079 and K9 the kiosk sits at big0 ~74 °C (peaks 80-85), below the
83 °C control point. sustainable_power 500: IPA trims from the 70 °C
switch-on, little capped ~1.5 GHz, GPU cooled half the time, mean little
clock 1087 vs 1178-1193 MHz with step_wise, and nothing back: big0 mean
73.5-74.1 vs 73.5-73.6 °C, power 4.27-4.46 vs 4.20-4.24 W (noise).
sustainable_power 1200: little cap 1668 MHz, GPU cooled 9 % of the time,
big0 mean 75.5 °C, max 85, 4.35 W; step_wise right after 76.6 °C, max 84,
4.50 W (its 83 °C trip throttled all three 28 % of the time). **1200 is
now the DT default (0062)**: IPA stays out of the way at the kiosk load
and still shares one budget above 83 °C. The heavy-load case (4 busy
loops, §5.3) has not been rerun under IPA.

## 6. CPU idle (patches 0034, 0035)

### 6.1 PSCI and timers

- **PSCI v0.1** ("Using PSCI v0.1 Function IDs from DT"): cpu_suspend
  0xC4000001, cpu_off 0x84000002, cpu_on 0xC4000003 (as the vendor DT). No OSI,
  no SYSTEM_SUSPEND, no AFFINITY_INFO. power_state uses the original format.
- Timers: arch timer 26 MHz (per core, lost in core power down) + MCT
  (`samsung,exynos8895-mct`). **`mct-comp` is the broadcast clockevent**
  (`/proc/timer_list`: event_handler `tick_handle_oneshot_broadcast`).
- perf PMUs: `arm,cortex-a53-pmu` (SPI 24-27), `samsung,mongoose-pmu` (SPI
  40-43); mainline `arm_pmuv3` knows both.

### 6.2 States (0034)

From the vendor DT, mapped 1:1 onto `arm,idle-state` + `ARM_PSCI_CPUIDLE`:

| State | `arm,psci-suspend-param` | entry / exit / residency |
|---|---|---|
| `cpu-sleep-little` (vendor BOOTCL_CPU_SLEEP) | 0x00010000 (core power down, aff level 0) | 35 / 90 / 750 µs |
| `cpu-sleep-big` (vendor NONBOOTCL_CPU_SLEEP) | 0x00010000 | 30 / 75 / 2000 µs |

`local-timer-stop` (MCT broadcast). Config `CPU_IDLE CPU_IDLE_GOV_MENU
CPU_IDLE_GOV_TEO DT_IDLE_STATES ARM_PSCI_CPUIDLE EXYNOS8895_CPUPM`; menu
governor in use, driver `psci_idle`.

### 6.3 The PMU writes Samsung's EL3 needs (0035)

Samsung's EL3 does not power a core down in CPU_SUSPEND by itself. The vendor
(`exynos-powermode.c` + `cal-if/exynos8895/pmucal_cpu_exynos8895.h`) runs
`cal_cpu_disable(phycpu)` before the PSCI call and `cal_cpu_enable(phycpu)`
after; hotplug uses the same pair (CPU_DYING → disable, CPU_STARTING →
enable).

| Step | Register | Off (before PSCI) | On (after) |
|---|---|---|---|
| PMU core config | CPUn_CONFIGURATION 0x16480000 + 0x2000 + 0x80 × n, bits [3:0] | 0 | 0xF |
| Big droop detector (n < 4) | DD_DA_INPUT_0 0x16840000 + 0x400 × n, bit 0 | 0 (before the PMU write) | 1 (after) |

`drivers/soc/samsung/exynos8895-cpupm.c` (`CONFIG_EXYNOS8895_CPUPM`,
arch_initcall, only on `samsung,exynos8895`):

- A CPU PM notifier: CPU_PM_ENTER writes config 0; CPU_PM_EXIT and
  CPU_PM_ENTER_FAILED write 0xF. cpuidle-psci calls `cpu_pm_enter()` on the
  idling CPU with interrupts off, right before the PSCI call. **No droop
  detector writes**: S-Boot leaves them at 0, already the vendor's "off" value.
- At init: clear bit 0 of both CLUSTERn_CPUSEQUENCER_OPTION registers (S-Boot
  leaves the big cluster armed for cluster power down, §11.1), and apply the
  CPU-related part of the vendor's `pmucal_lpm_init`: CPUn_OPTION,
  CLUSTERn_NONCPU_OPTION, CLUSTERn_L2_OPTION (logged before → after).
- Logs per CPU `exynos8895-cpupm: cpuN = core n, config 0x… status 0x…`, the
  cluster lines and the central sequencers.
- **Safety switch**: without `exynos8895_cpupm.idle=1` a late initcall marks
  every idle state above WFI disabled on every CPU (`idle states disabled on 8
  CPUs`), and until then the notifier refuses power down (NOTIFY_BAD), so the
  boot cannot hang in idle. `idle=1` is in CONFIG_CMDLINE (idle on from boot).
- Hotplug is not handled: it needs the write right before CPU_OFF, because a
  core whose config is 0 powers off at its next WFI.

PMU registers (base 0x16480000), boot (S-Boot) value → value after 0035 init:

| Register | S-Boot | After init / vendor |
|---|---|---|
| CPUn_CONFIGURATION 0x2000 + 0x80n | 0x8000000F (all) | running 0xF; while idle 0x80000000 |
| CPUn_STATUS +4 | 0x0007000F / 0x1007000F; 0x104C0000 while powered down | — |
| CPUn_OPTION 0x2008 + 0x80n | 0x1001019F (boot core 0x0101019F) | boot core → 0x1101019F; vendor: [5:0] = 0x1F, bit 12 = 0, bit 28 = 1 (bit 12 was never set; bits 28/16 already set on the others) |
| CLUSTER0 (big) CPUSEQUENCER_OPTION 0x2488 | **0x1001** (bit 0 = 1: armed) | 0x1000 |
| CLUSTER1 (little) CPUSEQUENCER_OPTION 0x24A8 | 0 | 0 |
| CLUSTERc_NONCPU_OPTION 0x2408 / 0x2428 [13:8] | 0x1F20 / 0x1F60 | 0x1F (already) |
| **CLUSTERc_L2_OPTION 0x2608 / 0x2628** | **0 / 0** | **0x10000** (bit 16 = 1, bit 17 = 0) |
| CENTRAL_SEQ_CONFIGURATION 0x200 / MIF 0x240 | 0x00010000 (bit 16 = 1: not armed) | unchanged (vendor clears it only in SICD enter) |
| EMBEDDED_CMU_CPUCL0_SYS_PWR_REG 0x1438 | 0xFFFFFFF0 (= `cluster0_off` value) | — |
| 0x1384 / 0x13F8 / 0x14B8 | 0xFFFFFFFF / 3 / 1 (= `cluster0_off` values) | — |
| 0x3C20/24, 0x45C0/C4 (`cluster0_on`) | 1 / 1 | 1 |
| UP_SCHEDULER 0x120 | 0 | vendor 3 (not changed) |
| TOP_PWR(_MIF)_OPTION 0x2C48 / 0x2CC8 | 1 | vendor bits 31:30 = 3 (not changed) |

### 6.4 Status and measurements

- Every core enters and leaves state1 (usage grows, time ≈ the whole sleep).
- Soak with all 8 CPUs idling: 140 s, ~15,000 idle entries, bursts of pinned
  tasks on all CPUs and a 100 MB UFS read every 60 s (≈ 200 MB/s): no freeze
  (the previous version froze ~60 s into the same setup).
- K2 short runs on phone 1 (panel): `/root/idlestress.py N` (one process per
  CPU, random 0.5-4 ms sleeps): 45 s quiet ≈ 92,000 core power downs, 40 s with
  the test page ≈ 48,000 (page still 60 fps): no hang, no kernel message.
- Not covered: hours, overnight idle, docked on DP. Two hard freezes of phone 2
  happened docked with idle on (during `apt install` with Firefox running;
  while restarting Firefox after Chromium): nothing in the journal or kernel
  log, temps 68-75 °C, 2.6 GB free: looks like an idle hang, not heat or
  memory. If it freezes again, the remaining differences from `pmucal_lpm_init`
  are system-level (§9.3).
- Power value of core idle: under the kiosk load none (−1386 mA disabled vs
  −1421 mA enabled); quiet with Firefox paused ~0.15 W (3.5 W disabled vs
  3.3 W enabled).

### 6.5 Hotplug

`online=0` works; `online=1` fails for both clusters (`CPUn: failed to come
online`, `failed in unknown state : 0x0`), the core stays offline until a
reboot. Most likely explanation: without the PMU core config write CPU_OFF
never really powered the core off, so CPU_ON has nothing to power up. Fix would
be the vendor pair in the hotplug path (config 0 right before CPU_OFF, 0xF on
CPU_STARTING). Not needed so far.

## 7. Power domains and MIF devfreq

### 7.1 Power domains (patches 0048, 0054, 0055)

PMU power domain registers: CONFIGURATION at `0x16484000 + 0x20 × n` (write
0xF on / 0 off), STATUS at +4 (poll [3:0]; off reads 0x001C0000, on 0x3000F;
vendor `exynos8895-pm-domains.dtsi`). Mainline `samsung,exynos5433-pd`
(`exynos-pm-domains.c`) does exactly the vendor's plain sequences. With
`pd_ignore_unused` dropped, genpd turns off every described domain without
consumers at `late_initcall_sync`. **Describe only unused domains**: dpu0/dpu1
(display) and g3d stay out of DT until they have consumers, or genpd turns them
off under the display/GPU. A bus access to a powered-off block hangs the bus.

At boot all 15 domains were on: abox, cam, dbg, dcam, dpu0, dpu1, dsp, g2d,
g3d, isphq, isplp, iva, mfc, srdz, vpu; plus **VTS** (PMU 0x41A0) as a 16th.

| Patch | Domains |
|---|---|
| 0048 | cam, isphq, isplp, srdz, dcam (vendor parent chain; off order dcam → srdz → isplp → isphq → cam), dsp, g2d, mfc, vpu |
| 0054 | `samsung,exynos8895-pd-{abox,iva,vts}` (+ binding): a vendor step before power-off on a second reg range |
| 0055 | DT pd_abox, pd_iva, pd_vts |

Pre-off steps (0054): **abox** `ABOX_CA7_OPTION` (PMU 0x2528) bit 16 = 1;
**iva** VMCU_CTRL 0x136D0028 bit 0 = 0, then 0x136D0000 bit 0 = 0 (they read 3
and 5); **vts** `MUX_CLK_VTS_CMUREF` 0x14001000 bit 0 = 0 (it already was),
wait bit 16. ABOX/IVA/VTS STATUS (0x16484004 / 0x144 / 0x1a4) = 0x001C0000.
Result: 12 domains off in `pm_genpd_summary`, no "pre-off step failed" or
"disable failed".

Left on: dpu0/dpu1 (display), g3d (K4), dbg (CoreSight; the vendor keeps it
`disabled`/unmanaged). The modem is already off: PMU `CP_STAT` (0x16480038) = 1
(CP_PWRDN_DONE); `CP_CTRL_NS` is secure, not readable.

Measured: switching the first 9 off at runtime under the kiosk load showed no
difference (−1530 mA all on, −1616 mA off, −1551 mA back on; noise ±100 mA):
below ~0.4 W, probably because their clocks were already auto-gated and only
leakage was left.

**Power on → off again fails** (see §11.4): a domain switched back on cannot be
switched off again without the vendor's CMU restore. Fine for once-at-boot
genpd; any domain that gets a runtime-PM consumer (MFC, G3D) needs the restore.

### 7.2 GPU domain (K4, written, untested)

Patches 0066-0068 (HANDOFF-GPU.md §9.1, TESTPLAN-SLEEP.md part A). Notes from
the hand test:


Vendor g3d_off, done by hand on phone 1: EMBEDDED_G3D_CONFIGURATION
0x164840e0 = 0 (STATUS → 0x001C0000 at once); CMU_G3D +0x100 bit 4 = 0, +0x140
bit 4 = 0 (PLL lock bit 29 clears). Back on: restore +0x140 0xA0A00412, +0x100
0x10 (values read before); +0x148 already reads the vendor "off" value
0x10000001 while on. 1.10 W → 1.08 W (within noise); the GPU rendered normally
afterwards. Panfrost already runtime-suspends (shader cores and L2 down, 50 ms
autosuspend). For a driver: the Mali driver refuses DVFS while the domain is
off and sets no rate at power on; Panfrost suspends its devfreq on runtime
suspend, so the same holds; the 0053 MIF vote must drop while the GPU is off.
Plan: HANDOFF-GPU G3c (pd_g3d with the CMU_G3D pre/post writes 0x13800100 /
0x140 / 0x148, Panfrost runtime PM). Low priority.

### 7.3 MIF DVFS through ACPM

ECT (§12.3) MIF data, decoded by `scripts/ect-parse.py`:

| MIF kHz | PLL_MIF (0x16000100) | CMU_TOP regs (ECT dvfs_mif list) | MINLOCK INT min |
|---|---|---|---|
| 2093000, 2002000 | idx 0, 1 | — | 400000 (fvmap 0 µV: not used) |
| **1794000** (boot) | idx 2: M=414 P=3 → 3588 MHz | PLL_SHARED1 0x140, CORE_BUS mux 0x1034 = 1, div 0x1834 = 0 | 400000 |
| 1540000 / 1352000 | idx 3 / 4 | mux 2 / 3 | 267000 |
| 1014000 | idx 5 | mux 4 | 107000 |
| 845000 … 208000 | **PLL off** (DDR from the switch clock, PLL_SHARED1 retuned) | mux 5, top idx 6…11 | 107000 |

MINLOCK big-CPU → MIF minimums: 2808 MHz → 845, 2704-1469 → 676, 1261 → 546,
≤ 1170 → 208 MHz; also G3D → INT minimums. (The vendor DT's cpufreq `mif-perf`
asks much more: big 2314 → MIF 1794, little 1690 → MIF 1014.) Vendor devfreq:
MIF 421-2093 MHz (boot 1794), INT 107-667 MHz, INTCAM, DISP, CAM, all through
ACPM; suspend drops MIF/INT to `suspend_freq`.

Protocol (found by hand, `scripts/acpm-tool.py`):

1. **Channel 1, once**: per MIF level `{level, kHz, DATA_INIT 5, INT min}` for
   1794000 … 208000 (10 levels), then `{10, 1794000, 5, SET_CONST 1}` (vendor
   `exynos8895_mif_constraint_parse`). Every reply `0x003f0000, kHz`. INT then
   follows the MIF constraint inside the APM.
2. **Channel 0**: `{0 (MIF), kHz, FREQ_REQ 0, 0}`, the same as the CPUs. The
   reply echoes the rate. FREQ_GET answers 0: read the CMU (PLL_MIF / 2 when
   on, else the switch path).

Not tested: step 2 without step 1. Before 0049 the `clk_rate` of the ACPM
`mif` and `int` clocks read 0.

By-hand results (kiosk, CPUs pinned): 1794 MHz (PLL_MIF 3588, PLL_SHARED1 1866)
−1335 mA; 1540 MHz (3078, 1866, stable bit clear); 845 MHz (PLL off,
PLL_SHARED1 1690) −1315 mA; 421 MHz (PLL off, 842) −1235 mA, temps 1-3 °C
lower. DP 1080p fine at every step; every switch back to 1794 clean.

### 7.4 Implementation (patches 0049-0053, 0056, 0057)

| Patch | What |
|---|---|
| 0049 | ACPM DVFS op `set_constraint_table` (ch 1, DATA_INIT/SET_CONST); clk-acpm sends the MIF table at probe, reads MIF back (PLL_MIF / 2, else the last rate set), seeds the last rate from the hardware |
| 0050 | exynos-bus: `samsung,cpufreq-parent` = passive governor with cpufreq as parent |
| 0051 | DT: MIF OPP table 421-1794 MHz, `bus-mif` node, `required-opps` on every CPU OPP (big ≤1170 → 421, 1261 → 546, ≥1469 → 676; little → 421) |
| 0052 | exynos-bus `samsung,devfreq-voters` + `samsung,voter-levels`: other devfreq devices set a PM QoS minimum on the bus, applied from a work item (§11.3) |
| 0053 | the GPU votes MIF 421/1014/1352/1540/1794 MHz at 260/338/385/455/546 MHz (vendor `gpu_dvfs_table`) |
| 0056 | exynos-bus `samsung,min-switch-interval-ms`, `samsung,down-hold-ms`: a change that comes too early keeps the rate, a delayed work runs `update_devfreq()` later |
| 0057 | DT: bus-mif 20 ms interval (the vendor also waits 20 ms between MIF changes), 100 ms down-hold |

Config: `EXYNOS_PM_DOMAINS PM_DEVFREQ DEVFREQ_GOV_PASSIVE
ARM_EXYNOS_BUS_DEVFREQ` (pulls in `DEVFREQ_EVENT_EXYNOS_PPMU`);
`pd_ignore_unused` removed from CMDLINE, `clk_ignore_unused` stays.

Boot noise, harmless: "exynos-bus bus-mif: failed to add devfreq dev with
passive governor" (deferral until cpufreq is up); one "cpu cpu0: Failed to set
required opps: -16" (the OPP core links the MIF table lazily). Raise the floor by
hand: `echo 1794000000 > /sys/class/devfreq/bus-mif/min_freq`.

### 7.5 MIF results

- Without the GPU vote (0048-0051 only): bus-mif 421-676 MHz, PLL_MIF off,
  **vkmark 492** vs 797 with MIF pinned at 1794: the GPU starved. With 0052 +
  0053: vkmark **1040** (conditions not recorded), MIF follows the GPU (546 →
  1794, 455 → 1540), 421-676 MHz when idle, 0 GPU timeouts.
- Later vkmark (7 scenes × 4 s in sway, `PANVK_DEBUG=sync`): 660 with the kiosk
  running, 417 with Firefox paused (GPU at 260 → MIF 421), 758 paused with MIF
  pinned at 1794. With the sync flag vkmark waits on the CPU every frame, the
  GPU stays at its lowest OPP and the score follows MIF: a property of the 0053
  vote table, not the rate limit (GPU votes raised MIF at once, 338 → 1014).
  Open: a MIF floor while a Vulkan/GL client runs.
- **Switch rate** (before → after 0056/0057): kiosk ~3.5/s → 0.25/s; Firefox
  paused ~25/s → 2.65/s. Before, the sugov threads kept changing the CPU OPPs
  and every change dragged MIF along through `required-opps`.
- **DP underruns** (counter in `/sys/kernel/debug/dri/1/DP-1/exynos_dp_link`,
  4K30 = `swaymsg output DP-1 mode 3840x2160@30Hz`, HBR2 x2): before the rate
  limit, 1080p60 kiosk 3 in the first 6 min (1 at boot), 4K30 45 s at 676 MHz
  with 98 switches: 1, 4K30 with `min_freq` 1794: 0. After: 1080p 0 in 6 min;
  4K30 1 in the first 5 s after the mode set, then 0 (3 switches). So 676 MHz is
  enough bandwidth for 4K30; the rare underruns came from the DRAM switch
  itself. A display bandwidth vote is not needed for now.
- Power: kiosk 5.2-5.45 W vs 5.6-5.9 W before MIF scaling (sensors 79-92 vs
  84-95 °C), ~0.3-0.5 W; quiet (Firefox paused) 3.3 W vs 3.7 W with MIF pinned
  at 1794 (~0.35 W).
- K5 (lighter GPU → MIF vote), phone 1 panel, test page `dash` keeping the GPU at
  546 MHz at 1440×2960/60 fps (67 of 70 s, also from a clean boot; so MIF at 1794): MIF free 2.50-2.52 W (60 fps,
  longest gap 33-67 ms, 24 % CPU); max 1014: 2.37 W then 2.55 W on repeat (gap
  17 ms, 27-28 %); max 676: 2.70 W (gap 33 ms, 33 %: memory starves the page,
  power rises). No clear gain; a bandwidth-driven governor (PPMU,
  `samsung,exynos-ppmu-v2`, addresses from the vendor `um_list`) is the proper
  fix if it comes back.
- MIF sometimes sits at 676 rather than 421 while quiet (phone 1): not chased.
- **Traffic-driven MIF (2026-12-14 study): no counters to read yet.** The
  vendor dreamlte kernel does *not* scale MIF from memory traffic:
  `CONFIG_EXYNOS_WD_DVFS` (the PPMU load path in `exynos8895_bus_mif.c` /
  `governor_simpleinteractive.c`) and `CONFIG_EXYNOS_BCM` are off; MIF is
  the max of PM QoS floors (CPU constraint table, GPU `gpu_dvfs_table`
  column 5, DECON/BTS bandwidth, DP ≥ 148.5 MHz pixel clock → 1352 MHz,
  ≥ 533 MHz → 1540 MHz, a 1794 MHz boot floor for 40 s), plus requests the
  APM firmware sends on ACPM channel 5 (`acpm_noti_mif_callback`, trigger
  unknown). The vendor tree has **no PPMU/BCM base addresses for 8895**
  (no `um_list`, no nodes; `exynos-bcm.c` takes them from a firmware blob).
  The counter IPs exist: BCMPPC_DVFS / BCMPPC_DEBUG gates in CMU_MIF0-3
  (0x16000000 + 0x201c etc.), BCM_CPUCL0/1, BCM_G3D0-3 in CMU_CORE, BCM_DPUD0-2
  in CMU_DPU0, all PPMU v2 register layout in the vendor driver (PMNC 0x04,
  CNTENS 0x08, PMCNT0-3 0x34-0x44, CCNT 0x48, EV0-3 0x200-0x20c; events
  0x0/0x1 read/write active, 0x4/0x5 read/write data). The DVFS plugin
  firmware holds no CMU_MIF/BCM addresses either (no literals, no MOVT).
  A PPMU-driven `exynos-bus` (mainline `samsung,exynos-ppmu-v2` +
  simple_ondemand, CPU/GPU tables kept as floors) needs those addresses
  found on the hardware first.
- Not done: 208/286 MHz levels, INT/DISP scaling, a stability run of hours.

### 7.6 Clock gating (P3 / K8)

- CMU `CMU_CONTROLLER_OPTION` (+0x800) bit 28 (auto clock gating) = 1 on **all
  33 CMUs**; bit 29 (power management) only on APM, BUS1, BUSC, CMU(TOP), CORE,
  MIF0-3, PERIS. The vendor also uses per-gate Q-channels (`QCH_CON_*`) and
  `BUS_COMPONENT_DRCG_EN` in the sysregs. Mainline has `auto_clock_gate` +
  `drcg_offset` in `clk.c` (gs101, 5515).
- With `clk_ignore_unused`, 161 of 487 clocks in `clk_summary` have a rate; 179
  gate clocks are hardware-enabled with no consumer: CMU_TOP 54, PERIC1 37,
  PERIS 26, FSYS1 23, FSYS0 22, PERIC0 16. Many feed devices that work without
  claiming their clocks (UFS, PCIe Wi-Fi, SD, DP, USIs), so dropping
  `clk_ignore_unused` would gate live hardware. With auto gating on, the gain is
  small. Low priority; if done, read `CLK_CON_GAT_*` (manual vs auto bits) first
  and make every driver claim its clocks.

## 8. Power measurements and kernel power goals

### 8.1 Method

No input power meter; the fuel gauge's `current_now` measures the battery side.
Hold the charger off and the input low so the battery carries the load:

```sh
B=/sys/class/power_supply/max77865-battery; C=/sys/class/power_supply/max77865-charger
echo inhibit-charge > $B/charge_behaviour; echo 100000 > $C/input_current_limit
for i in $(seq 10); do sleep 3; cat $B/current_now; done   # average, negative = draw
echo auto > $B/charge_behaviour; echo 1800000 > $C/input_current_limit
```

Compare averages before/after each change (same load, same screen state) plus
the TMU zones. Keep each run ≤ 60 s. Phone scripts (not in the repo):
`/root/meas.sh <label>` / `/tmp/meas.sh` (12 × 2 s after 6 s settle),
`meas2.sh` / `meas3.sh` (also CPU busy, process CPU, GPU/MIF averages, zones;
`PAT=chromium`). Load-noisy runs (browser) need long averages. Use
`stats/time_in_state`, not `scaling_cur_freq`, for the CPU clock (§11.6).

### 8.2 Floors

| Setup | Power | Notes |
|---|---|---|
| Phone 1, panel on (brightness 12), Chromium SIGSTOPped, all patches to 0060 | **1.15 W** | 0.3 % CPU, MIF 484 / GPU 260 MHz avg, max zone 36 °C |
| Phone 1, panel, test page `dash` (60 fps, longest frame gap 17 ms) | 2.12 W | 25 % CPU, MIF 1479 / GPU 409 MHz, 43 °C |
| Phone 2, docked TV 1080p60, Firefox paused (sway drives the TV) | **3.25-3.3 W** | CPUs ~1 % busy, max zone 80 °C |
| Phone 2, docked, kiosk running | 5.4-5.5 W | 94 °C. Before MIF scaling and the domain work the docked kiosk (Firefox, software rendering) froze the phone after ~2 h on the HDMI adapter, big cores at 80-92 °C, already at the first throttle trip (2314 → 2002 MHz) |
| Android docked at rest | well under 1 W | |

On the docked phone ~3.3 W quiet is mostly static: the big cluster never powers
down, DP/DECON2, Wi-Fi, rails, and leakage at ~80 °C. Leakage grows with
temperature, so a lower floor also lowers the cost of every load. Why Android
runs cool: the vendor kernel switches off what nobody uses (cluster power down,
system idle, GPU domain, bus DVFS), the hardware composer keeps the GPU out of
composition, and the scheduler keeps light work on the little cores.

`dash` = a local test page (not in the repo) run fullscreen in the kiosk
Chromium: four canvas line charts redrawn every frame, a small table updated
twice a second, one CSS animation and a blurred glow; its frame rate read from
the tab title through DevTools (`curl -s 127.0.0.1:9222/json`).

### 8.3 Goals

Out of scope (user, 2026-12-12): CPU/GPU frequency caps and kiosk page
optimisation. Order: K1 → K2 → K3 → K4 → K5 → K6 → rest. (The older work list
P0-P5 maps to: P1/P1b power domains = done; P2 MIF = done; P3 = K8; P4 = K3;
P5 = K4.)

| # | Goal | Status |
|---|---|---|
| K1 | Big cores at 1703 MHz while ~1 % busy | **not real**: 20 s of `time_in_state` with Chromium stopped: big 19.9 s at 741 MHz, little 19.1 s at 455 MHz, every CPU < 1 % busy, EAS on. The 1703 MHz was a `scaling_cur_freq` sample |
| K2 | Idle stability | short runs pass on the panel (§6.4); long and docked runs open |
| K3 | Big-cluster power down (CPD) | 0064/0065, off by default: stable 15 min with the kiosk (177k entries, 0 timeouts) but no measurable gain under the kiosk (~4.5 W either way); ~0.13 W in quiet (TESTPLAN-DOCKED §6). On at boot: not worth it for the kiosk alone |
| K4 | GPU domain off when idle | written (0066-0068), untested; ~0.02 W plus the MIF vote now dropping while the GPU sleeps (§7.2) |
| K5 | Lighter GPU → MIF vote | no clear gain on the panel (§7.5) |
| K6 | Thermal IPA | **done**: 0062 + udev rule, big0 zone, big + little + GPU as actors; sustainable_power 1200 from a 30-min A/B with the kiosk (§5.4) |
| K7 | System idle (SICD) / s2idle | s2idle written (0069-0072), untested; SICD deferred, no gain docked (§10) |
| K8 | INT / DISP bus DVFS, clock gating | open; INT follows MIF in the APM, DISP not scaled, gating gain low (§7.6) |
| K9 | Direct scanout of a fullscreen client | **done docked** (0076-0078 + `s8-gbm-linear.so`): sway's GPU time 1.5 s/10 s → 0, kiosk 4.75 → 4.62-4.66 W (TESTPLAN-SCANOUT.md). Panel (scale 3) not checked |
| K10 | What the DP output costs | **link parked while the output is off (0079, ~0.93 W saved, #82)**; live TV output ~1.15 W, hub ≈ 0 (§8.6); plugged-in readings low by ~0.4 W. Earlier: docked quiet 3.25 W (phone 2) vs panel 1.15 W (phone 1), not a fair A/B. First fix: 0061 (panel frames stopped while docked). Measure with `s8-dock-diag` (§8.6); all freezes so far were docked |

### 8.4 K9: why sway composites every frame

Panfrost fdinfo (`profiling` = 1): in 10 s sway used 3.2-3.8 s of GPU time,
Chromium 15-21 s (engines summed).

1. At scale 3 the panel is 480×986.67 logical, so a fullscreen window is
   1440×2958: wlroots logs "Primary buffer size mismatch". Scale 4 (360×740,
   Android's logical size) removes the message, sway's GPU time stays.
2. The software cursor ("Falling back to software cursor on output DSI-1"):
   hiding it (`seat seat0 hide_cursor 100`) changed nothing.
3. **Chromium's buffers are never the output size**: WAYLAND_DEBUG shows
   ARGB8888 dmabufs of 2000×2960, 2080×3328, 2560×3040 … (no subsurfaces,
   opaque region set), cropped by a viewport. The DECON driver (0040) scans out
   whole buffers only; the display debugfs shows only sway's three 1440×2960
   XR24 swapchain buffers ever added. The driver also exposes an unused second
   plane (plane-1).

Options, each its own project: DECON source crop (and stride) so cropped client
buffers can be scanned out, or a Chromium setting that allocates exactly sized
buffers; plus panel scale 4 or an evenly dividing window size.

### 8.5 Browser kiosk measurements (phone 2, docked, 2026-12-09)

Summary in README "Kiosk (Chromium)". Details that matter for power work:

- **Pinning cpufreq** (userspace governor at the current rate) took ~200 mA off
  vs schedutil under Firefox (−1335 vs −1530…−1616 mA); schedutil pushes the
  big cores high for the browser.
- Firefox costs ~2.2 W over the quiet floor. Hidden (window on another
  workspace) it drops from ~240 % to 12 % CPU: the cost is drawing, not
  scripts. WebRender profiler HUD: ~12 fps, ~150 ms CPU per frame (Renderer
  ~50-60 ms, scene/display list ~25 ms), ~4 tiles re-rasterized per frame: the
  page never stops changing, so the 30 fps cap never applies. 720p or 1080p30
  changed little.
- Firefox on the little cores (`taskset -a -p 0xe1`): **5.40 W → 4.22 W**, big
  probes 87-94 → 78-82 °C.
- Renderer × TV mode (Firefox, 24 s each, not settled): software 1080p60 5.41
  W (30 % of 8 CPUs busy, MIF 676), software 4K30 5.52 W (maybe invalid, see
  the `pkill` pitfall in §11.6), ~1.5-2.2 cores in every case. Fair back-to-back on
  DP-1 1080p: **GPU 6.0 W** (GPU 326, MIF 1098 MHz) vs **software 5.1 W** (MIF
  676). At 30 fps cap: software 11 fps, GPU 26 fps (same CPU; GPU made 2.4× the
  frames). At a real 8 fps: software 4.00 W (192 % CPU, MIF 676), GPU 4.43 W
  (155 %, GPU 340, MIF 1197), GPU with MIF max 676: 4.09 W. GPU rendering costs
  ~20 % less CPU per frame; most of its extra power is the 0053 MIF vote.
- Chromium 156 (`--ignore-gpu-blocklist --enable-gpu-rasterization
  --enable-zero-copy`) renders correctly on Panfrost: GPU 260 MHz, MIF ~633-676,
  3.58-3.71 W (not a clean A/B vs Firefox's 4.0 W: phone cooler, big ~67 vs
  ~75 °C).
- Chromium cores × refresh ("page fps" = `requestAnimationFrame` rate over 10 s
  through DevTools, `/root/fps.sh`; Chromium's own FPS counter shows compositor
  frames and hides a saturated main thread):

  | Setup | Power | Page fps | Chromium CPU | GPU / MIF | Big cores |
  |---|---|---|---|---|---|
  | little 0,5-7, 30 Hz | 3.94 / 3.99 W | 2.8 / 2.1 | 231 % | 260 / 633 | 71-75 °C |
  | all, 30 Hz | 4.35 / 4.77 W | 27.8 / 27.9 | 194-195 % | 283 / 747-776 | 78-87 °C |
  | all, 30 Hz, first minutes (Grafana loading) | 4.6-5.3 W | 27 | | 307-379 / 1141-1241 | 79-85 °C, big max 2.0 GHz once (thermal) |
  | all, 60 Hz | 5.71 W | 48-50 | 230 % | 538 / 1772 | 82-85 °C, rising |
  | little, 60 Hz | 3.58-3.81 W | 2-5 | 209-283 % | 260 / 590-633 | 67-76 °C |

  On the little cores the renderer main thread sits at ~92 % of one A53 (CDP
  profile, `/root/cdpprof.py`: Blink native 38 %, Grafana scripts 34 %, the
  dashboard page 23 %); 30 vs 60 Hz there made no consistent difference. Two
  single 3.3-3.5 W readings for all cores at 30 Hz were not reproduced (charger
  cut in): ignore. Default now: all cores, TV at 1080p30.

### 8.6 Docked heat and throttling (K10, 2026-12-12)

User report: docked on the TV the phone runs hot and throttles, where
Android DeX on the same phone did not; 1080p or 4K makes little
difference. Scanout at 1080p30 reads ~0.25 GB/s, at 4K30 ~1 GB/s: if the
mode barely matters, the cost is not in the pixels. It is static (on
whenever docked) or CPU (Chromium).

What is known: the kiosk's big cores sit at 80-87 °C (§8.5), right on the
big0 passive trip (83 °C, step_wise, §5.2), so they throttle. The docked
quiet floor (3.25 W, phone 2) against the panel floor (1.15 W, phone 1)
came from two phones in different states (phone 2 was hot from the
kiosk), so it does not say how much DP itself costs.

Differences from Android found in the code:

1. **The panel kept running while docked** (fixed by 0061, untested on
   the phone). DECON0 never masked its TE trigger: with the panel output
   off it still read S-Boot's black 1440×2960 buffer at 60 Hz (~1 GB/s,
   as much as 4K30 on the TV) and sent it over DSI to a sleeping panel.
   0061 masks the trigger while the panel CRTC is off, as the vendor does.
2. **The vendor masks the panel trigger after every update even with the
   panel on** (`decon_reg_wait_update_done_and_mask`): frames only when
   something changed. Ours sends 60 frames/s always; fbcon's direct fbdev
   writes rely on that. A panel-side power goal, not docked.
3. **Charging heat is outside every measurement here**: the §8.1 method
   holds the charger off. Docked, the phone also runs the charger (5 V,
   up to 1.8 A in). The battery usually sits above 50 °C docked, so it
   is not charging; the charger thermistor read ~70 °C from feeding the
   system (HANDOFF-BATTERY.md). 0063 caps the charge current while the
   charger is hot (vendor rule), which only matters when it charges.
4. No cluster power down (K3: second attempt 0064/0065, off by default,
   §9.4), step_wise instead of IPA (K6: 0062, §5.4), no system idle (K7:
   deferred, §10), and Chromium's main thread on the big cores.

**Measuring it:** `s8-dock-diag` (rootfs, `/usr/local/bin`) runs on one
docked phone, back to back, with the charger held off: `kiosk`, `quiet`
(Chromium SIGSTOPped), `panel-frames` / `panel-stop` (0061 off / on, read
at each panel CRTC disable, so the script cycles the panel output with the
backlight left off), `dp-off` (sway `output DP-1 power off`: DECON2 and
the stream stop, link and USB stay). Per step: battery-side power (mean,
sd), CPU busy and mean clock per cluster (`time_in_state`), idle residency
per CPU, devfreq means, zone temperatures with their rise, cooling states,
the busiest IRQs. Output in `/root/dock-diag-<date>.txt`. Reading it:

- `quiet` − `dp-off` = what the running TV output costs (DECON2, DP
  stream, its memory reads);
- `panel-frames` − `panel-stop` = what 0061 saves;
- `kiosk` − `quiet` = Chromium;
- `quiet` itself, against the 1.15 W panel floor, = static docked cost
  (USB 3 hub link, DP PHY, charger and rails, leakage at the current
  temperature): if it is large, unplug the TV but keep the hub (and then
  the hub too) and run `STEPS=quiet`;
- a DECON or s2mm005 IRQ rate far above the refresh rate, or a USB
  controller IRQ in the thousands, is a bug of its own.

First run (phone 2, kernel #80, 2026-12-14, TV 1080p30 over a 2-lane
RBR link, zones 64-68 °C, 40 s per step, separate runs): `quiet` 3.01 W,
`dp-off` 2.78 W, `quiet` again 2.96 W (sd 0.22 each). **The running TV
output costs ~0.2 W**; ~2.8 W stays with DECON2 and the stream stopped.
Cable split, same session, panel output off, Chromium paused:
HDMI cable out with the hub kept 1.71 W (56 °C); hub out too, charger
offline 2.11 W (53 °C). The rise unplugged is a measurement artefact
(probable, not yet checked): with `input_current_limit` 100 mA the
charger still feeds the system ~0.4-0.5 W, so every plugged-in reading
here is battery-side only and low by that much (differences between
plugged-in steps stay valid). Corrected: hub alone ≈ 0 W; **a connected
TV costs ~1.1 W even with sway's output off** (link trained, PHY / alt
mode up), the stream itself ~0.2 W. Phone 2 unplugged (2.1 W, panel
off, 53 °C) is still well above phone 1's 1.15 W panel floor (36 °C):
leakage, touch IRQs and phone differences not separated. Hot case not run.

Why a connected TV costs ~1.1 W with sway's output off (read-only, same
day): `clk_summary`, genpd, regulators, runtime PM and devfreq show no
display/DP change between output on and off (only G3D off, GPU/MIF/core
bus lower). In the driver, CRTC disable → `e8895_dp_stream_off()` only
clears `VIDEO_EN`: the link stays trained (idle pattern), the sink stays
in D0, the PHY, `PMU_DP_PHY_ENABLE`, AUX and LDO37 (VDD_DP_3P3) stay on.
Only HPD low (`e8895_dp_hpd_work`) calls `e8895_dp_power_off()`. DECON2 /
DP clocks are enabled once at probe (`devm_clk_bulk_get_all_enabled`)
and stay on in every state, unplugged included. Fix to try: on stream off
with HPD still high, sink to D3 and the same power-off but keep
`connected` (caps already read); `e8895_dp_link_on()` powers on again
when `!powered` (it does not today). Part of the 1.1 W is leakage (8 °C
cooler unplugged), so the gain is ≤ 1.1 W.

**Fixed by 0079** (kernel #82, phone 2, 2026-12-14): the link is parked
(PHY, PMU DP PHY, AUX, LDO37 off, connector kept connected, EDID cached)
whenever nothing streams. `dp-off` A/B by `exynos8895_decon.park_link`:
on 1.67 / 1.69 W, off 2.61 W: **~0.93 W saved**, the same as unplugged.
Off/on cycles retrain fine (1080p30), IRQ_HPD while parked powers up,
answers and parks again. With the picture on, `quiet` is 2.83 W: a live
TV output costs ~1.15 W over a parked one (link at RBR x2, vs 2), so the
gain is real only while sway's DP output is off (e.g. an idle blank).
Touch: `s8-panel-auto` inhibits the s6sy761 input while the TV has the
picture (`/sys/class/input/inputN/inhibited`, 7 → 0 IRQ/s); s8-displayd's
touch-wake still applies when the panel is the only display. Side find: the s6sy761 touchscreen keeps interrupting with the panel
off (12 IRQ/s, ~200 i2c transfers/s on 108e0000, phone 2's broken
screen); the vendor turns touch off with the display. Small, but wakes cpu0.

## 9. Big-cluster power down (K3): open

### 9.1 Vendor mechanism

CPD and SICD are done by `exynos-powermode.c` outside PSCI's normal state
handling:

1. When the last CPU of a cluster goes idle with enough expected residency
   (`cpd_residency` 3000 µs), Linux runs the PMU `cluster0_off` sequence (incl.
   `CLUSTERn_CPUSEQUENCER_OPTION` bit 0 = 1: 0x16482488 big, 0x164824A8
   little) and calls PSCI CPU_SUSPEND with power_state **0x01000000** (state id
   0, type 0, affinity level 1; `psci_suspend_customized_finisher()` in
   `vendor-kernel/arch/arm64/kernel/psci.c`).
2. On exit it runs `cluster0_on` and clears the bit.
3. CPD is used **only for the big (non-boot) cluster** (`is_cpu_boot_cluster()`
   blocks the A53 cluster). The M2 cluster leaks the most.
4. SICD (whole-SoC idle): power_state 0x00000001 (state id 1, type 0, affinity
   0), needs every IP in the `idle-ip` list idle (§10).

Mainline has no hook for "write PMU registers before a cluster PSCI suspend",
and PSCI v0.1 means no OSI (so no `ARM_PSCI_CPUIDLE_DOMAIN` in OSI mode).

### 9.2 Attempt in kernels #64-#66 (former patches 0061/0062, deleted 2026-12-12; the numbers are reused)

What they did, for the next attempt:

- PSCI: `psci_set_suspend_override()` in `drivers/firmware/psci/psci.c`: a CPU
  PM notifier picks the power_state of this CPU's next suspend (only for states
  that lose context, so `cpu_suspend`/`cpu_resume` stay).
- exynos8895-cpupm: the last big core (all online big cores in core power down,
  tick stopped, expected sleep ≥ `cpd_residency_us` 3000) runs cluster0_off
  (SYS_PWR, QCH, CLKSTOP_OPEN, CLKSTOP, CPUSEQUENCER_OPTION bit 0) and suspends
  with 0x01000000; the first big core to wake runs cluster0_on (QCH and CLKSTOP
  CONFIGURATION, wait STATUS, clear the sequencer bit). A cpufreq transition
  notifier blocks CPD and wakes the cluster (IPI, wait) during big-cluster
  frequency changes. Off by default: `/sys/module/exynos8895_cpupm/parameters/cpd`,
  counters `cpd_entries`, `cpd_exits`, `cpd_wake_timeouts`; #65/#66 added
  `cpd_short` (< 100 µs), `cpd_long` (≥ 1 ms), `cpd_seq_off` and `cpd_mode` (0
  full, 1 PMU sequences only with the core PSCI state, 2 PSCI cluster state
  only). Logger `/root/cpdtest.sh MODE SECONDS` (counters to `/root/cpdlog`,
  fsync at 10 Hz).
- Boot state: the bootloader leaves the cluster0 "off" values in place
  (SYS_PWR 0xfffffff0, QCH 0xffffffff, CLKSTOP_OPEN 3, CLKSTOP 1), QCH and
  CLKSTOP CONFIGURATION/STATUS 1/1, sequencer status 1.

Results:

- **#64, full sequence, quiet, 20 s: hang.** Counters rose ~13,000/s (238,191
  entries = exits, 0 wake timeouts), sequencer status 1 at every sample, big
  cluster at 1469 MHz instead of 741: each cluster suspend ends at once. A
  minute after `cpd` was set back to 0 the phone answered ping but not ssh
  (processes stuck).
- #65, mode 0, 3 s: hung inside the window (no counters).
- **#66, mode 2** (PSCI 0x01000000, no PMU writes), 10 s: 19,913 cluster
  suspends, 19,912 shorter than 100 µs, PSCI almost never refused (cpuidle
  `rejected` +1..+6 per big core), entries stopped growing partway. **The phone
  hung ~30 s after the run, with cpd back at 0.** So the firmware's handling of
  the cluster state alone breaks the system later when the cluster does not
  really power off: it probably tears down cluster state (L2/coherency) and only
  rebuilds it on a real cluster power-up.
- ramoops kept nothing, not even across a warm reboot (a /dev/kmsg marker was
  gone): pstore is no help for these hangs. Three forced restarts in total.

### 9.3 Lead: the vendor's one-time PMU init is mostly missing

Read-only check of the 101 PMU entries of `pmucal_lpm_init`
(`pmucal_system_exynos8895.h`; phone scripts `/root/lpmcheck.sh` +
`/root/lpm_pmu.txt`) on #66: **61 differ** from the vendor values. Not set by
S-Boot:

| Register(s) | Now | Vendor |
|---|---|---|
| SEQ_TRANSITION0-2 (0x220-0x228) | 0 | 0x80640066, 0x80690065, 0x80650080 |
| SEQ_MIF_TRANSITION0-3 (0x260-0x26c) | 0 | 0x80640066, 0x80690065, 0x80650080, 0x80010003 |
| UP_SCHEDULER (0x120) [1:0] | 0 | 3 |
| TOP_PWR(_MIF)_OPTION [31:30] | 0 | 3 |
| TOP_PWR_APM_OPTION, every `<block>_OPTION` and `MEMORY_<block>_OPTION` [1:0] | 1 | 2 |
| TCXO / EXT_REGULATOR(_MIF) DURATION3 [19:0] | 0xFFF.. | 0x658 / 0xbad / 0x80f |
| LOGIC_RESET_*_DURATION0, CLKSTOP_*_DURATION2 | 0xFFFFFFFF | 0x33 / 1 in their fields |
| PMU_DEBUG bit 0, RESET_CMU_MIF_OPTION bit 0, PS_HOLD_CONTROL bit 31 | 0 | 1 |
| EMBEDDED_CMU_CPUCL1_SYS_PWR [3:0], CLKSTOP_OPEN_CPUCL1 [1:0] | 0xF, 3 | 0, 0 |

The other 42 table entries are outside the PMU, in blocks that may be powered
off: not read. Also not set: the HCHGEN clock muxes.

Plan (K3 and K7): apply the whole PMU part of `pmucal_lpm_init` at boot, the way
0035 applies its CPU part; check that nothing else changes (one boot, the idle
soak, the power numbers); then retry CPD in mode 0 for a few seconds, counting
PSCI return codes and time per cluster suspend and reading
CLUSTER0_CPUSEQUENCER_STATUS before the "on" sequence. Every test ≤ 60 s, with a
forced restart expected.

### 9.4 Second attempt (patches 0064, 0065, 2026-12-12, untested)

- **0064** `psci_set_suspend_override()`: a hook in
  `psci_cpu_suspend_enter()`, called on the idling CPU after the CPU PM
  notifiers, for states that lose context; it may return another
  power_state. Same idea as the deleted attempt's hook.
- **0065, PMU init**: the 68 PMU values of `pmucal_lpm_init` that 0035 does
  not write (PS_HOLD_CONTROL left out: power off) are compared at boot and
  each difference is logged; `exynos8895_cpupm.lpm_init=1` (command line, or
  written once at runtime) applies them. HCHGEN and DRCG (outside the PMU)
  are not written.
- **0065, CPD**, off unless `exynos8895_cpupm.cpd=1` is written: big-core
  idle mask under a raw spinlock (CPU PM ENTER/EXIT); the override, on a
  big core with ≥ `cpd_residency_us` (3000) to sleep and every online big
  core in core power down, runs cluster0_off and returns `cpd_state`
  (0x01000000). The first big core back (EXIT or ENTER_FAILED) runs
  cluster0_on. A cpufreq transition of the big policy sets a block and,
  if the cluster is off, IPIs a big core and waits.
- Differences from §9.2: the PMU init; the vendor's droop detector step
  (`DD4_DD_DA_INPUT_0`, 0x16841000 bit 0: cleared before off, restored to
  the bootloader's value after on; the vendor sets it to 1); the QCH and
  CLKSTOP **CONFIGURATION/STATUS waits** of cluster0_on (0x3C20/0x3C24,
  0x45C0/0x45C4).
- Counters: `cpd_entries`, `cpd_exits`, `cpd_wake_timeouts`,
  `cpd_freq_wakes` in `/sys/module/exynos8895_cpupm/parameters/`.
- Test: docs/TESTPLAN-DOCKED.md §5 and §6.

## 10. System idle and suspend (K7)

**s2idle written 2026-12-12, untested (TESTPLAN-SLEEP.md part B).**
`CONFIG_SUSPEND` + `PM_DEBUG`/`PM_SLEEP_DEBUG` (pm_test). No platform
suspend ops, so `mem` = s2idle: tasks frozen, devices suspended, CPUs in the
deepest cpuidle state (core power down when `exynos8895_cpupm.idle=1`) with
the tick frozen. What the drivers do:

- UFS (0069): link, device and clocks stay up (spm_lvl 0, system
  suspend/resume skipped): hibern8 and clock gating were never tested and
  the root is on UFS.
- Charger (0070): refuses with -EBUSY while a charger is online, because
  the limit, the 0-50 °C pause and the charger watchdog kick live in its 5 s
  poll; `max77865_charger.sleep_on_charger=1` overrides. On battery the poll
  stops and runs again on resume.
- Type-C (0071/0072): `wakeup-source` (the I2C core arms the IRQ), poll work
  stopped, one read on resume.
- Wake sources: power key and Bixby key (gpio-keys `wakeup-source`, gpa
  wakeup EINTs, which stay enabled; pinctrl writes no PMU wake mask without
  retention data, only a warning), USB-C.
- Not handled: brcmfmac's PCIe D3 with a host driver that has no PM ops
  (may lose Wi-Fi), DRM keeps scanning out (turn the panel off first), the
  dwc3 gadget disconnects (USB network drops).
- Phone script: `s8-sleep-test freezer|devices|platform|sleep|gpu`.

Earlier decision (still true for SICD): no gain for the docked kiosk.

Decision 2026-12-12: no gain for the docked kiosk. SICD needs every block
of the vendor's idle-IP list idle, DECON included, and the TV is scanned
out all the time; s2idle only helps with the screen off and the kiosk
stopped. The notes below stay for later.

Vendor suspend (`exynos-pm.c`): PSCI CPU_SUSPEND with **power_state
0x03000000** (state id 0, affinity level 3; `PSCI_SYSTEM_SLEEP` = index 133),
from the last CPU, after programming the PMU wakeup masks (`0x16480000 +
0x610/0x614/0x618/0x644`, values in the vendor DT `wakeup-masks`) and saving the
EINT/GIC pending state. It does **not** use PSCI SYSTEM_SUSPEND (which this
PSCI v0.1 firmware does not offer, so mainline `psci_system_suspend()` cannot be
used). The APM takes part (MIF/INT to `suspend_freq`). SICD uses 0x00000001
(§9.1).

Plan:

1. **s2idle** first, no platform code (done, see above): `SUSPEND`,
   `PM_SLEEP` with the cpuidle states. Wakeup
   sources: power key (gpio-keys, `wakeup-source` already set), USB-C (S2MM005
   IRQ), charger IRQ. Saves only what drivers suspend.
2. **SICD / suspend-to-RAM**: vendor-like platform code: the PMU init of §9.3,
   PMU wakeup masks, EINT wakeup configuration (pinctrl alive), then CPU_SUSPEND
   0x03000000 (or 0x00000001 for SICD) from the last CPU. Big job, after K2/K3;
   low priority for a docked phone.
3. Power domains for blocks with drivers (GPU, MFC, DPU, CAM) need the extra
   CMU steps around power on/off (§7.1, §7.2, HANDOFF-GPU.md).

## 11. Dead ends and lessons

### 11.1 Idle hangs and what fixed them

1. **Idle states alone hang the boot** (after uniLoader's "booting the kernel",
   before the console; the same DT with `CPU_IDLE` off booted). Cause: Samsung's
   EL3 needs the PMU core config write around CPU_SUSPEND (§6.3).
2. **Adding the core config + big droop detector writes still hung the same
   way.** Cause: S-Boot leaves big CLUSTER0_CPUSEQUENCER_OPTION bit 0 set
   (0x1001). As soon as all four big cores power down (early in boot), the PMU
   most likely cut the whole cluster with its L2; the firmware had only been
   asked for core suspend, so it had not cleaned the cache. The vendor clears the
   bit when the first core of a cluster comes online and sets it only around its
   own CPD sequence. Fix: clear it at init; drop the droop-detector writes.
3. **Then it booted and idled, but froze hard intermittently** (once right after
   enabling cpu1 with all little cores on, once ~1 min into idle; nothing in
   ramoops, ping dead). Fix: the CPU part of `pmucal_lpm_init` (L2_OPTION 0 →
   0x10000 on both clusters, boot-core CPUn_OPTION). An earlier reading that
   CPUn_OPTION bit 12 was set was wrong; bit 12 was never set.
4. Since then no idle freeze on the panel; two docked freezes on phone 2 remain
   unexplained (§6.4).

Lesson: bring idle up with the safety switch (states disabled, enable per CPU:
one little, all little, one big, all big), and compare PMU registers against
`pmucal_lpm_init` before blaming the firmware.

### 11.2 Cluster power down

See §9.2: the full vendor sequence and the PSCI cluster state alone both hang
the phone (the latter ~30 s later). Do not retry without the PMU init of §9.3.

### 11.3 0052 first version: GPU devfreq self-deadlock

Calling `dev_pm_qos_update_request` from the GPU devfreq POSTCHANGE notifier
hung the GPU (`gpu sched timeout` at 28 s, vkmark stuck, devfreq sysfs hung).
sysrq-w: `devfreq_cooling_set_cur_state` → `dev_pm_qos_update_request` (holds
`dev_pm_qos_mtx`) → GPU devfreq set_target → notifier →
`dev_pm_qos_update_request` again. Fix: apply the vote from a work item.

### 11.4 Power domain cycling

From S-Boot's state, a domain powers off at once (STATUS 0x001C0000). Switched
back on (0xF, STATUS 0x0009000F), a second power-off times out and stays at
0x0009000F (sequencer stuck in the power-down request); writing 0xF again
recovers. Power-on leaves CMU defaults (Q-channels / bus LPI handshake not
answering). The vendor `*_on` / `*_save` sequences restore the CMU registers
(QCH_CON_*, CONTROLLER_OPTION, DRCG) on every power-on; runtime PM needs that.

### 11.5 Wrong early assumptions (from the vendor-source study)

- DVFS on channel 5: wrong, it is channel 0 (5 is APM → AP notifications).
- "Everything is resident" (no `dynamic-plugins` in DT): wrong, Linux must load
  the DVFS plugin (§2.3).
- FREQ_GET to read rates: returns 0 (§2.1).
- ECT must be dumped from RAM with a reserved-memory node: not needed, it is in
  S-Boot on the boot LUN (§12.3), and the fvmap gives the voltages.
- A53 capacity "≈ 400-450 at equal MHz": measured 601 per MHz (439 at max).
- TMU "one-point trimming, 6 + 3 probes": the fuses say two-point, 6 + 7
  probes.

### 11.6 Measurement pitfalls

- `scaling_cur_freq` keeps the last rate set before the core went idle: the
  "big at 1703 MHz while idle" of K1 was such a sample. Use
  `stats/time_in_state`.
- `dd`/`read()` on `/dev/mem` fail with EFAULT for MMIO; dump word by word with
  `devmem` (45 KB SRAM in about 30 s). `busybox` is not in the rootfs: copy the
  workspace's `busybox/busybox` to `/usr/local/bin/`.
- Battery measurements: the charger can cut in; a reading that does not repeat
  is suspect. Browser load noise is ±100 mA (~0.4 W).
- Firefox: prefs removed from user.js stay in prefs.js (reset with explicit
  defaults); `gfx.webrender.software = true` sticks once set, GPU rendering
  needs `gfx.webrender.all = true` and `software = false` (Firefox ESR
  blocklists this GPU; check fdinfo GPU time). `layout.frame_rate` does nothing
  on Wayland unless `widget.wayland.vsync.enabled = false`. After `pkill`
  Firefox reopened on the powered-off panel, which invalidated one run set.
  Firefox's WebRender drawing errors on Panfrost (square rounded corners,
  glows as hard boxes) are the same with `PAN_MESA_DEBUG=noafbc`, `nocrc`,
  `nofp16`, `linear` and with unoptimized shaders: probably a Panfrost v6
  shader/compiler issue (not isolated; Mesa main cloned on phone 2 at
  `/root/mesa-main`, not built).
- Chromium: segfaults in libxkbcommon (`xkb_state_update_mask`) on the keymap
  wvkbd/wtype leave (`swaymsg input type:keyboard xkb_layout us` before the
  start); tries and fails Vulkan with `PAN_I_WANT_A_BROKEN_VULKAN_DRIVER` set;
  segfaults on SIGTERM (harmless); in `swaymsg exec`, commas split commands.

## 12. Reference

### 12.1 Vendor source map

| Topic | File (under `vendor-kernel/`) |
|---|---|
| CPU/idle/cpufreq/thermal DT | `arch/arm64/boot/dts/exynos/exynos8895.dtsi` (cpus ~L190-310, cpufreq ~L492, acpm ~L2436, devfreq ~L2484, TMU ~L4552, cpufreq-ufc ~L5071), `exynos8895-tmu-sensor-conf.dtsi`, `exynos8895-pm-domains.dtsi`, `exynos8895-dreamlte_common.dtsi` (ECT address) |
| cpufreq | `drivers/cpufreq/exynos-acme.c`, `exynos-ufc.c` |
| ACPM | `drivers/soc/samsung/acpm/{acpm.c,acpm_ipc.c,acpm_ipc.h,fw_header/framework.h}`, `include/soc/samsung/acpm_ipc_ctrl.h` |
| CAL / DVFS / fvmap / ECT | `drivers/soc/samsung/cal-if/{cal-if.c,acpm_dvfs.c,fvmap.c,vclk.c}`, `cal-if/exynos8895/*` (`cmucal-sfr.c`, `cmucal-node.c`, `pmucal_cpu_exynos8895.h`, `pmucal_system_exynos8895.h`), `drivers/soc/samsung/ect_parser.c`, `include/dt-bindings/clock/exynos8895.h` (ACPM_DVFS_* ids) |
| idle / CPD / SICD | `drivers/cpuidle/cpuidle-exynos64.c`, `drivers/soc/samsung/exynos-powermode.c`, `arch/arm64/kernel/psci.c` (custom power states) |
| suspend | `drivers/soc/samsung/exynos-pm.c` |
| thermal | `drivers/thermal/samsung/exynos_tmu.c` (`exynos8895_tmu_*`) |
| DVFS plugin firmware | `firmware/exynos8895_acpm_dvfs.fw.ihex` |

Mainline reuse: `drivers/firmware/samsung/` (exynos-acpm, -dvfs, -pmic),
`drivers/mailbox/exynos-mailbox.c`, `drivers/clk/samsung/clk-acpm.c`,
`arch/arm64/boot/dts/exynos/google/gs101.dtsi` (CPU OPP + ACPM pattern),
`exynos850.dtsi` (mbox/SRAM nodes), `drivers/pmdomain/samsung/exynos-pm-domains.c`,
`drivers/devfreq/exynos-bus.c`.

### 12.2 Useful commands

```sh
# CPU PLLs (decode: M=(v>>16)&0x3ff P=(v>>8)&0x3f S=v&7; FOUT=M*26/(P<<S) MHz; bits 31/29 enable/lock)
busybox devmem 0x16800120 32   # big
busybox devmem 0x16900120 32   # little
# ACPM initdata
for o in 0 4 8 c 10 14 18 1c; do busybox devmem $((0x16502850+0x$o)) 32; done
# PMU core config / status of physical core n (0-3 big, 4-7 little)
busybox devmem $((0x16482000 + 0x80*n)) 32; busybox devmem $((0x16482004 + 0x80*n)) 32
busybox devmem 0x16482488 32   # big CPUSEQUENCER_OPTION (bit 0 must be 0)
# Power domain status (0x001C0000 = off)
cat /sys/kernel/debug/pm_genpd/pm_genpd_summary
# TMU: CONTROL, codes, trim
busybox devmem 0x10080020 32; busybox devmem 0x10080040 32; busybox devmem 0x10080000 32
for z in /sys/class/thermal/thermal_zone*; do echo $(cat $z/type) $(cat $z/temp); done
echo 90000 > /sys/class/thermal/thermal_zoneN/emul_temp   # never >= 110000; 0 to stop
# cpufreq / EAS
cat /sys/devices/system/cpu/cpufreq/policy{0,1}/stats/time_in_state
cat /sys/devices/system/cpu/cpu*/cpu_capacity /proc/sys/kernel/sched_energy_aware
ls /sys/kernel/debug/energy_model/
# idle
grep . /sys/devices/system/cpu/cpu*/cpuidle/state1/{name,usage,time,rejected}
for f in /sys/devices/system/cpu/cpu*/cpuidle/state1/disable; do echo 0 > $f; done   # 1 = off
cat /proc/timer_list | grep -A3 "Broadcast device"
dmesg | grep cpupm
# MIF
cat /sys/class/devfreq/bus-mif/{cur_freq,trans_stat}
echo 1794000000 > /sys/class/devfreq/bus-mif/min_freq
# load
taskset -c 1 sh -c 'while :; do :; done' &      # big core = cpu1
perf stat -e cycles -C 1 -- sleep 1             # cross-check the real clock
```

`scripts/acpm-tool.py` (on the phone, ACPM through /dev/mem): `regs` (MIF/INT
clock registers), `chans` (channel table), `send`, `mif-init` (the ch-1
constraint table), `mif KHZ`. Hold cpufreq on the userspace governor while
sending on ch 0 by hand (see its docstring). `scripts/ect-parse.py` prints any
ECT DVFS domain and the MINLOCK tables.

### 12.3 ECT (Exynos Characteristic Table)

- Ships inside S-Boot on the boot LUN `/dev/sdb`: magic "PARA", version 003j,
  44904 bytes at byte offset 285696. Blocks: PLL, DVFS, ASV, GEN, NEWTIME,
  THERMAL, MINLOCK. Read it from there; no RAM dump needed.
- At runtime S-Boot also puts it at 0xA0000000, size 0x19000 (vendor
  `exynos8895-dreamlte_common.dtsi`: `ect { parameter_address;
  parameter_size; }`); the vendor kernel `memblock_reserve()`s it. Our dts does
  not reserve it, so Linux reuses that memory.
- Holds per-ASV-group voltage tables, `BIGTURBO` (GEN params), margins, the
  MIF/CPU MINLOCK tables (§7.3) and the `dvfs_mif` CMU register lists. Parsing
  layout: vendor `ect_parser.c`. Mainline does not parse the ECT (gs101 has an
  empty `ect {}` node); OPP values are put in DT instead.
