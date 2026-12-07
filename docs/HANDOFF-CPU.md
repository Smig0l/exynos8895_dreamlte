# Handoff: Galaxy S8 (dreamlte) mainline — CPU clocks, DVFS, idle, thermal, scheduling, PM

Study file (2026-12-07). Nothing here is implemented yet: it records what
the current kernel does for the CPUs, what the vendor kernel does, what
mainline (7.4-rc5, `linux/` @ d14d00a5fea1) already has that can be reused,
and the work list to get there. It was written from the sources only (no
phone at hand), so every "runtime check" below still has to be run on the
device before code is written against it.

References used: `vendor-kernel/` (Samsung 4.4, lineage-20.0, fetched with
`scripts/fetch-sources.sh --with-vendor`) and `linux/`.

## 1. Where we are today

| Item | State in our kernel | Notes |
|---|---|---|
| 8 CPUs online | ✅ | PSCI `cpu_on` (EL3 in S-Boot), `enable-method = "psci"` |
| CPU topology | ✅ | `cpu-map`: cluster0 = 4× A53 (MPIDR 0x100-0x103, cpu0-3), cluster1 = 4× Mongoose M2 (MPIDR 0x0-0x3, cpu4-7). Boot CPU is an **A53** |
| PMU (perf) | ✅ in DT | `arm,cortex-a53-pmu` (SPI 24-27), `samsung,mongoose-pmu` (SPI 40-43); mainline `arm_pmuv3` knows both |
| Timer | ✅ | arch timer 26 MHz + MCT (`samsung,exynos8895-mct`) |
| CPU frequency scaling | ❌ | `config-dreamlte.sh` does `-d CPU_FREQ`. CPUs stay at whatever S-Boot left (unknown, see §8) |
| CPU idle (beyond WFI) | ❌ | `-d CPU_IDLE`, no `idle-states` in DT. Only WFI |
| CPU hotplug | ✅ (generic) | PSCI `cpu_off`/`cpu_on`, `echo 0 > /sys/devices/system/cpu/cpuN/online` should work (untested) |
| Thermal (TMU) | ❌ | `-d THERMAL`. **No temperature reading and no throttling at all** |
| Scheduler | generic CFS/EEVDF, no EAS | no `capacity-dmips-mhz`, no energy model, so the scheduler treats M2 and A53 as equal |
| Suspend (s2idle / mem) | ❌ | `-d SUSPEND -d HIBERNATION` |
| Memory bus (MIF) DVFS | ❌ | stays at the boot level set by S-Boot/APM |
| Power domains | ❌ | no `power-domains` anywhere; `pd_ignore_unused clk_ignore_unused` on the cmdline |
| PMIC (S2MPS17, SPEEDY bus) | ❌ | not needed for CPU DVFS: the APM firmware drives the buck voltages itself (§3) |

What mainline knows about the 8895 clocks (`drivers/clk/samsung/clk-exynos8895.c`):
CMU_TOP, PERIS, PERIC0/1, FSYS0/1 only. **No CMU_CPUCL0/CPUCL1, no CMU_G3D,
MIF, MFC, DPU.** CMU_TOP exposes only the `*_CPUCL0_SWITCH` /
`*_CPUCL1_SWITCH` clocks (the safe "switch" parent used while a cluster PLL
relocks), not the cluster PLLs.

## 2. Hardware facts (from the vendor DT and CAL)

### Clusters and names (watch out)

The vendor kernel names the clusters the **other way round** from the
cpu-map:

| Vendor name | CPUs (mainline numbering) | Core | CMU block | PLL | ACPM DVFS id |
|---|---|---|---|---|---|
| CPUCL0 / "MNGS" | cpu4-7 (MPIDR 0x0-0x3) | Mongoose M2 (big) | 0x16800000 | PLL_CPUCL0 (pll_1050x) | `dvfs_cpucl0` = index 2 (`ACPM_DVFS_CPUCL0` 0x0B040002) |
| CPUCL1 / "APOLLO" | cpu0-3 (MPIDR 0x100-0x103) | Cortex-A53 (little) | 0x16900000 | PLL_CPUCL1 (pll_1051x) | `dvfs_cpucl1` = index 3 (`ACPM_DVFS_CPUCL1` 0x0B040003) |

`PLL_CON0` is at offset 0x0120 of each CMU block: P = bits [13:8], M = bits
[25:16], S = bits [2:0], ENABLE bit 31, STABLE bit 29;
FOUT = M × 26 MHz / (P × 2^S). (Source:
`vendor-kernel/drivers/soc/samsung/cal-if/exynos8895/cmucal-sfr.c`,
`cmucal-node.c`.)

### Frequency tables (vendor DT `exynos8895.dtsi`, `cpufreq` + `cpufreq-ufc`)

Little (A53, cpu0-3), kHz: 1690000 1456000 1248000 1053000 949000 832000
715000 598000 455000. (CAL lists 1794/1898/2002 MHz too, but the user
max-limit table caps the little cluster at **1690 MHz**; min-freq 455 MHz.)

Big (M2, cpu4-7), kHz: 2314000 2158000 2002000 1937000 1807000 1703000
1469000 1261000 1170000 1066000 962000 858000 741000. Max 2314 MHz with all
cores; the CAL/MIF table goes to 2808 MHz and the vendor `exynos-acme`
reads a `BIGTURBO` table from the ECT (§2, ECT) that allows a higher clock
when only 1-2 big cores are online. Treat >2314 MHz as "turbo, later".

The DT also has a per-frequency `current = <...>` list for each CPU (µA,
same order as the tables above, 9 entries little / 13 big). Together with
the voltages these give the energy model (§6).

**Voltages are not in the DT.** They come from the ASV group of the chip,
stored in the **ECT** (Exynos Characteristic Table) and in the APM's
"fvmap" (frequency/voltage map in APM SRAM). See §3.

### DVFS is owned by the APM firmware (ACPM)

On the 8895 every DVFS domain (MIF, INT, CPUCL0, CPUCL1, G3D, INTCAM, CAM,
DISP, G3DM, CP) is changed by the **APM** (a Cortex-M core in the PMU
block) running Samsung's **ACPM** firmware. Linux sends "set rate X kHz on
domain N"; the APM relocks the PLL, sets the buck voltage over SPEEDY (it
owns the S2MPS17 bucks) and applies ASV margins.

`cal_dfs_set_rate()` → `IS_ACPM_VCLK(id)` → `exynos_acpm_set_rate()`
(`vendor-kernel/drivers/soc/samsung/cal-if/{cal-if.c,acpm_dvfs.c}`):

```
cmd[0] = GET_IDX(id)      // 0 mif, 1 int, 2 cpucl0(big), 3 cpucl1(little), 4 g3d,
                          // 5 intcam, 6 cam, 7 disp, 8 g3dm(dvs), 9 cp
         | seq << 16      // 6-bit sequence number, added by the IPC layer
cmd[1] = rate in kHz
cmd[2] = 0 FREQ_REQ | 1 FREQ_GET | 2 MARGIN_REQ | 3 COLDTEMP_REQ | 4 POLICY_REQ ...
cmd[3] = 0
```

ACPM hardware (vendor DT):

| Block | Address | Notes |
|---|---|---|
| AP2APM mailbox | 0x16440000, SPI 39 | INTGR0 0x08 (AP→APM: `(1 << ch) << 16`), INTCR1 0x20, INTMR1 0x24, INTSR1 0x28 |
| APM SRAM | 0x16500000, 0xB400 bytes | `initdata-base = 0x2850` (struct `acpm_framework`) |
| PMU (APM reset/config) | 0x16488000 | `EXYNOS_PMU_CORTEX_APM_CONFIGURATION` |
| IPC channels used by Linux | 0 clock, 1 DVFS manager/devfreq, 4 acpm core, 5 acpm_dvfs | |

The ACPM framework image is loaded into SRAM **by the bootloader**; Linux
only reads `initdata`. The vendor driver can additionally load "dynamic
plugins" with `request_firmware()` when the SRAM plugin table says a plugin
is not attached yet (`plugins_init()` in `acpm/acpm.c`), and only then calls
`fvmap_init()` for the plugin whose name contains "dvfs". The 8895 DT has
no `dynamic-plugins` node, so most likely everything is resident, but this
**must be checked on the phone** (§8, check 2).

### Mainline already has an ACPM stack

`linux/drivers/firmware/samsung/exynos-acpm.c` (+ `-dvfs.c`, `-pmic.c`,
`-tmu.c`), `drivers/mailbox/exynos-mailbox.c`, `drivers/clk/samsung/clk-acpm.c`,
`drivers/thermal/samsung/acpm-tmu.c`. Users: gs101 (Pixel 6) and Exynos 850.

| | mainline gs101 | 8895 vendor | Consequence |
|---|---|---|---|
| Mailbox register layout | gs101: INTGR1 0x40; **exynos850-mbox**: INTGR0 0x08 bits [31:16], INTMR1 0x24 | INTGR0 0x08, `(1<<ch)<<16` | `samsung,exynos850-mbox` layout matches. Add `samsung,exynos8895-mbox` falling back to it |
| initdata offset | 0xa000 | 0x2850 | new `acpm_match_data` |
| top-level shmem struct | `reserved[2], chans, reserved1[3], num_chans` (chans @0x08, num_chans @0x18) | `plugins @0x00, num_plugins @0x04, ipc_channels @0x08, num_ipc_channels @0x0C, pid_framework @0x10, pid_max @0x14, ipc_ap_max @0x18, ...` | **same**: mainline's `num_chans` is the vendor `ipc_ap_max` (number of AP channels) at the same offset. Verify on the phone that `ipc_ap_max` ≥ 6 (§8 check 2) |
| per-channel struct | `id, reserved[3], rx_rear, rx_front, rx_base, reserved1[3], tx_rear, tx_front, tx_base, qlen, mlen, reserved2[2], poll_completion` | `id, field, owner, type, {rx_rear, rx_front, rx_base, rx_indr_buf, rx_indr_buf_base, rx_indr_buf_size, tx_rear, tx_front, tx_base, q_len, q_elem_size, credit, mbox_addr}, ap_poll` | **same layout** (68 bytes; rx_rear @0x10, tx_rear @0x28, qlen/mlen @0x34/0x38, poll flag @0x44); gs101's "reserved" words are the 8895's field/owner/type, indirection buffer and credit/mbox_addr. The AP uses the APM's `rx_*` as its TX queue and `tx_*` as its RX queue, exactly like mainline (`acpm_chans_shmem_init`) |
| seq number | bits [21:16] | bits [21:16] (`ACPM_IPC_PROTOCOL_SEQ_NUM` 16) | same |
| DVFS message | cmd[0]=id, cmd[1]=kHz, cmd[2]=0/1, cmd[3]=ms timestamp | cmd[0]=idx, cmd[1]=kHz, cmd[2]=0/1, cmd[3]=0 | same (timestamp probably ignored; verify) |
| clocks list | gs101 / exynos850 tables | mif, int, cpucl0, cpucl1, g3d, intcam, cam, disp, g3dm, cp | new `exynos8895-acpm-clk` table |
| CPU DT | `clocks = <&acpm_ipc GS101_CLK_ACPM_DVFS_CPUCL0>` + `operating-points-v2` → generic **cpufreq-dt** | — | same model for the 8895 |

So CPU DVFS on mainline is: **ACPM IPC (8895 variant) + mailbox + clk-acpm
+ OPP tables + cpufreq-dt + schedutil**. No PLL or PMIC code in Linux.

### ECT (Exynos Characteristic Table)

S-Boot puts the ECT at **0xA0000000, size 0x19000** (vendor
`exynos8895-dreamlte_common.dtsi`: `ect { parameter_address; parameter_size; }`)
and the vendor kernel `memblock_reserve()`s it. Our dts does **not**
reserve it: 0xA0000000 is inside the first memory bank, so Linux reuses
that memory and the ECT is probably overwritten early. It holds the
per-ASV-group voltage tables, `BIGTURBO`, margins, MIF/CPU constraint
tables. Mainline does not parse the ECT (gs101 hardcodes OPPs and has an
empty `ect {}` node); we only need it once, to read the voltages for our
chip → add a `no-map` reserved-memory node for it and dump it (§8, check 3).
The APM SRAM fvmap (after the DVFS plugin, see `cal-if/fvmap.c`,
`struct fvmap_header` / `struct rate_volt`) is a second source for the
same rate/voltage pairs.

### CPU idle states (vendor)

```
BOOTCL_CPU_SLEEP (A53)    : arm,psci-suspend-param = 0x0010000, entry 35 us, exit 90 us, min-residency 750 us
NONBOOTCL_CPU_SLEEP (M2)  : arm,psci-suspend-param = 0x0010000, entry 30 us, exit 75 us, min-residency 2000 us
```

Power state 0x00010000 = "power down, affinity level 0" (core power down,
"C2"). This maps 1:1 onto mainline `arm,idle-state` +
`ARM_PSCI_CPUIDLE`; nothing Exynos-specific is needed for the core level.

Cluster power down ("CPD") and system idle ("SICD") are done by
`exynos-powermode.c` **outside PSCI's normal state handling**:

1. When the last CPU of a cluster goes idle with enough expected residency
   (`cpd_residency` 3000 us), Linux writes `CLUSTERn_CPUSEQUENCER_OPTION`
   bit 0 = 1 in the PMU (`0x16480000 + 0x2488` cluster0, `+0x24A8`
   cluster1; vendor `pmucal_cpu_exynos8895.h`) and then calls PSCI
   CPU_SUSPEND with power_state **0x01000000** (state id 0, type 0,
   affinity level 1; `psci_suspend_customized_finisher()` in
   `vendor-kernel/arch/arm64/kernel/psci.c`).
2. On exit it clears the bit again.
3. CPD is **only used for the non-boot (big) cluster**
   (`is_cpu_boot_cluster()` blocks it for the A53 cluster).
4. SICD (whole-SoC idle) uses power_state 0x00000001 (state id 1, type 0,
   affinity 0) and needs every IP in the `idle-ip` list idle; skip it.

Mainline has no hook for "write a PMU bit before cluster PSCI suspend".
Options: (a) only core-level C2 at first (simple, most of the win on an
always-plugged phone); (b) a small `cpuidle-exynos8895` driver or a PSCI
domain with a genpd `power_off` callback that sets the sequencer bit, using
`ARM_PSCI_CPUIDLE_DOMAIN` (PSCI OSI is unlikely to be supported by
Samsung's EL3; check `psci: OSI mode supported` in dmesg).

### Thermal (TMU)

| Zone (vendor name) | TMU base | IRQ | Sensors bitmask | Mode | Cools |
|---|---|---|---|---|---|
| MNGS (big) | 0x10080000 | SPI 451 | 61 (0b111101: probes 0,2,3,4,5) | "balance" | cpu4 |
| APOLLO (little) | 0x10080000 | SPI 451 | 2 (probe 1) | max | cpu0 |
| GPU | 0x10084000 | SPI 452 | 1 (probe 0) | max | mali |
| ISP | 0x10084000 | SPI 452 | 6 (probes 1,2) | max | — |

Two TMU instances (0x10080000 "TMU_TOP"-like with 6 probes, 0x10084000 with
3). Sensor `TEM1002X`, one-point trimming, defaults: efuse 55, first point
25 °C, second 85 °C, `noise_cancel_mode 4`. Registers (vendor
`drivers/thermal/samsung/exynos_tmu.c`, `exynos8895_*` functions):
TRIMINFO 0x0 + 4×probe, CONTROL 0x20, CONTROL1 0x24 (NUM_PROBE), STATUS
0x28, CURRENT_TEMP1_0 0x40 / 4_2 0x44 / 7_5 0x48 (9-bit codes, probe 0-1 in
0x40, then 3 per register), AVG_CON 0x38, COUNTER_VALUE0/1 0x30/0x34,
INTEN0 0x110 (+0x10 per probe, probes ≥5 at 0x310), INTPEND 0x118 / 0x318,
EMUL_CON 0x160, thresholds RISE 0x50-0x5c / FALL 0x60-0x6c (8 levels).
The temperature conversion is the usual Exynos one (`code - error1 + 25`).

Trips (vendor): big passive 83 °C, hot 115 °C; little active steps
76/81/86/91/96/101 °C, hot 115 °C; GPU passive 88 °C. Thermal governor
`power_allocator`, sustainable power 2000 mW. Big-cluster CPU hotplug-out at
96 °C, in at 91 °C (`hotplug_out_threshold`).

Mainline `exynos_tmu.c` supports up to Exynos7/5433 (single probe per
instance). The 8895 TMU is the multi-probe generation (like 9810/gs101's
TMU_TOP, which gs101 now reaches through ACPM `acpm-tmu.c`). **On the 8895
the AP owns the TMU directly (plain MMIO, no ACPM call)**, so the work is a
new variant in `exynos_tmu.c` (or a small new driver): trim read per probe,
CONTROL/CONTROL1/AVG_CON setup, multi-probe read with max/"balance",
rising/falling threshold registers, IRQs. Note: the vendor also has
`earlytmu@10080000`, which just enables the TMU early in boot.

### Scheduler (vendor)

Vendor uses Samsung HMP (`CONFIG_SCHED_HMP`, up/down thresholds 524/214),
`schedtune` boost tables, the `interactive` / `blu_active` cpufreq
governors and a user cpufreq QoS driver (`exynos-ufc`). None of that is
upstream or wanted. Mainline equivalent: **EAS** (Energy Aware Scheduling)
with `schedutil`.

### Suspend (vendor)

`exynos-pm.c`: system sleep = PSCI CPU_SUSPEND with **power_state
0x03000000** (state id 0, affinity level 3; `PSCI_SYSTEM_SLEEP` = index 133),
after programming PMU wakeup masks (`0x16480000 + 0x610/0x614/0x618/0x644`,
values in the vendor DT `wakeup-masks`) and saving the EINT/GIC pending
state. It does **not** use PSCI `SYSTEM_SUSPEND`. The APM also takes part
(MIF/INT down to `suspend_freq`).

### Memory/bus DVFS (vendor)

devfreq MIF (421..2093 MHz, boot 1794 MHz), INT (107..667 MHz), INTCAM,
DISP, CAM — all through ACPM. CPU frequency pulls a minimum MIF frequency
(`mif-perf` tables in the vendor `cpufreq` node, e.g. big 2314 MHz → MIF
1794 MHz, little 1690 MHz → MIF 1014 MHz).

## 3. What needs to be done — CPU clocks and frequency

Ordered; each step is testable on its own.

1. **ACPM transport for the 8895** (`drivers/firmware/samsung/exynos-acpm.c`)
   - `samsung,exynos8895-acpm-ipc` match data: initdata 0x2850 and clock
     device name `exynos8895-acpm-clk`. The shared-memory layout is the same
     as gs101 (§2 table), so this should be a small patch.
   - Mailbox: `samsung,exynos8895-mbox`, `samsung,exynos850-mbox` fallback
     (or reuse that compatible), reg 0x16440000, SPI 39. The 850 needs a
     `pclk`; on the 8895 the APM mailbox clock is in CMU_APM (0x16400000),
     which mainline does not have → make the clock optional or rely on it
     being on (`clk_ignore_unused`).
   - SRAM node `0x16500000` size 0xB400 (`samsung,exynos8895-acpm-sram`,
     like `exynos850-acpm-sram`).
   - First test: `acpm_dvfs_get_rate()` for indexes 2 and 3 → current big /
     little frequency, compare with the PLL registers (§8, check 1).
2. **clk-acpm table** for the 8895: mif, int, cpucl0, cpucl1, g3d, intcam,
   cam, disp, g3dm, cp (index = order). New
   `dt-bindings/clock/samsung,exynos8895-acpm.h` (e.g.
   `EXYNOS8895_CLK_ACPM_DVFS_CPUCL0 2` = big, `..._CPUCL1 3` = little).
   Decide whether to rename for clarity (big/little) in the binding comments.
3. **DT**: `clocks = <&acpm_ipc ..._CPUCL1>` on cpu0-3 and `..._CPUCL0` on
   cpu4-7, two `operating-points-v2` tables (`opp-shared`) with the
   frequencies of §2, `clock-latency-ns` (gs101 uses 500000; measure the
   ACPM round trip), `opp-microvolt` from the ECT/fvmap of this phone
   (needed for the energy model only; the APM sets the real voltage).
4. **Kernel config**: `CPU_FREQ`, `CPU_FREQ_STAT`, `CPUFREQ_DT`
   (+ `CPUFREQ_DT_PLATDEV`), `CPU_FREQ_GOV_SCHEDUTIL` (default),
   `CPU_FREQ_GOV_PERFORMANCE`, `CPU_FREQ_GOV_POWERSAVE`,
   `CPU_FREQ_GOV_USERSPACE`, `MAILBOX`, `EXYNOS_MBOX`,
   `EXYNOS_ACPM_PROTOCOL`, `EXYNOS_ACPM_CLK`, `PM_OPP`, `ENERGY_MODEL`.
   Remove `-d CPU_FREQ` from `scripts/config-dreamlte.sh`.
5. **Limits**: keep the little max at 1690 MHz and big at 2314 MHz. Big
   turbo (BIGTURBO table: higher clock with ≤2 big cores online) later, as
   `opp-suspend`/boost OPPs (`turbo-mode`) once the ECT values are known.
   Never request rates outside the vendor tables: the APM looks the level up
   in its own table and the behaviour for unknown rates is not known
   (probably rounds; verify with FREQ_GET).
6. **Later**: MIF devfreq through ACPM (`mif` clock) with the devfreq
   **passive** governor following cpufreq (reproduces the vendor
   `mif-perf` CPU→MIF tables). Also the INT and DISP domains.

## 4. What needs to be done — CPU idle

1. DT `idle-states` with the two vendor states (§2), `cpu-idle-states` on
   each CPU, `entry-method = "psci"`.
2. Config: `CPU_IDLE`, `CPU_IDLE_GOV_MENU` (or `TEO`), `ARM_PSCI_CPUIDLE`,
   `DT_IDLE_STATES`; remove `-d CPU_IDLE`.
3. Test: `/sys/devices/system/cpu/cpu*/cpuidle/state1/{usage,time}`
   increasing; no hangs with USB gadget, UFS, Wi-Fi traffic; check the MCT
   or arch timer still wakes CPUs (the arch timer is per-core and is lost in
   core power down → the broadcast timer must be the MCT; mainline
   `exynos_mct` registers as a clockevent, verify `timer_list` shows a
   broadcast device).
4. Cluster power down for the big cluster (§2): only after step 3 is solid.

## 5. What needs to be done — thermal

1. TMU driver variant for the 8895 (§2): probe 0x10080000 (SPI 451) and
   0x10084000 (SPI 452), sensors via a per-zone probe mask. A clean design
   is one thermal sensor per TMU instance with `#thermal-sensor-cells = <1>`
   (probe index), then zones that pick probes, rather than the vendor's
   duplicated nodes at the same address.
2. Thermal zones in DT: big, little, GPU, ISP with the vendor trips; cooling
   maps to the cpufreq cooling devices (`#cooling-cells = <2>` on cpu0 and
   cpu4) and later to the GPU devfreq.
3. Config: `THERMAL`, `THERMAL_OF`, `CPU_THERMAL`, `CPU_FREQ_THERMAL`,
   `THERMAL_GOV_STEP_WISE`, `THERMAL_GOV_POWER_ALLOCATOR`,
   `EXYNOS_THERMAL`, `THERMAL_EMULATION` (testing). Remove `-d THERMAL`.
4. A critical trip (e.g. 110 °C, `type = "critical"`) → orderly power off.
5. Until this exists, avoid long full loads on all big cores (no
   software throttling at all; whatever hardware trip S-Boot configured is
   the only protection — check TMU CONTROL bit THERM_TRIP_EN at runtime).

## 6. What needs to be done — scheduling (EAS)

EAS turns on by itself when all of these are present:

- asymmetric capacities: `capacity-dmips-mhz` on every CPU. Vendor gives no
  DMIPS numbers. Measure: same single-threaded benchmark (e.g. `coremark`,
  or `sysbench cpu`) on cpu0 and cpu4 at a fixed frequency each, scale to
  M2 = 1024. Expect roughly A53 ≈ 400-450 at equal MHz (to be measured).
- an energy model: `dev_pm_opp_of_register_em()` (done by cpufreq-dt) from
  `dynamic-power-coefficient` + OPP voltages. Fit the coefficient from the
  vendor `current` lists: P = I × V per OPP, and
  P = C × V² × f → C = P / (V² × f) in µW/MHz/V² (needs the voltages first).
- `schedutil` governor, `SCHED_MC`, `ENERGY_MODEL`, frequency invariance
  (arm64 uses cpufreq's `arch_set_freq_scale`; there are no AMUs on these
  cores).
- Check: `cat /sys/kernel/debug/energy_model/*/` and
  `/proc/sys/kernel/sched_energy_aware` = 1; `dmesg | grep -i "EAS\|energy"`.

Without EAS but with capacities, the scheduler still does misfit-task
migration (big tasks to M2), which already helps.

## 7. What needs to be done — power management

1. **s2idle** first (no platform code): `SUSPEND`, `PM_SLEEP`, with the
   cpuidle states above. Wakeup sources: power key (gpio-keys,
   `wakeup-source` already set), USB-C (S2MM005 IRQ), charger IRQ. Saves
   only what the drivers suspend; the SoC stays at idle levels.
2. **Suspend-to-RAM**: needs a vendor-like platform suspend: PMU wakeup
   masks, EINT wakeup configuration (pinctrl alive), then PSCI CPU_SUSPEND
   with 0x03000000 from the last CPU (mainline `psci_system_suspend()` uses
   PSCI SYSTEM_SUSPEND, which S-Boot's EL3 may not implement: check
   `dmesg | grep psci` for the version and features). Big job; low priority
   for a docked phone.
3. **Power domains**: `samsung,exynos5433-pd` in mainline matches the 8895
   PD register pattern (`CONFIGURATION` write 0xF, wait on `STATUS` at +4;
   PD registers at `0x16484000 + 0x20 × n`, see
   `vendor-kernel/arch/arm64/boot/dts/exynos/exynos8895-pm-domains.dtsi`).
   Some domains need extra CMU steps around power on/off (e.g. G3D PLL, see
   HANDOFF-GPU.md). Only relevant for GPU/MFC/DPU/CAM, not the CPUs.
4. **CPU hotplug policy**: vendor hot-unplugs big cores under heat; on
   mainline let the thermal framework cap frequency instead; manual
   `online=0` for testing power.

## 8. Runtime checks to do on the phone first

Use `busybox devmem` (MMIO is allowed by `STRICT_DEVMEM`; `DEVMEM` is on).

1. **Current CPU clocks** (what S-Boot left):
   ```sh
   busybox devmem 0x16800120 32   # PLL_CON0_PLL_CPUCL0 (big M2)
   busybox devmem 0x16900120 32   # PLL_CON0_PLL_CPUCL1 (little A53)
   # FOUT = M*26/(P*2^S): M=(v>>16)&0x3ff P=(v>>8)&0x3f S=v&7, check bit31/29
   ```
   Cross-check with the cycle counter: `perf stat -e cycles -C 4 -- sleep 1`
   while a busy loop is pinned on cpu4 (`taskset -c 4 sh -c 'while :; do :; done'`).
2. **ACPM alive and layout**:
   ```sh
   for o in 0 4 8 c 10 14 18 1c; do busybox devmem $((0x16502850+0x$o)) 32; done
   ```
   Expect small offsets / counts (plugins, num_plugins, ipc_channels,
   num_ipc_channels, pid_framework, pid_max, ipc_ap_max, ...). Then dump the channel array at
   `0x16500000 + ipc_channels` and the plugin table: are all plugins
   `is_attached`? Is there a "dvfs" plugin with a firmware name the kernel
   would have to load?
3. **ECT**: add to the dts
   `ect@a0000000 { reg = <0 0xa0000000 0x19000>; no-map; };` under
   `reserved-memory`, boot, then
   `dd if=/dev/mem of=ect.bin bs=4096 skip=$((0xa0000)) count=25`
   (or `busybox devmem` loops). Header magic should be "PARA" / "ECT0";
   parse with the vendor `ect_parser.c` layout (DVFS blocks `dvfs_cpucl0`,
   `dvfs_cpucl1`, `dvfs_g3d`, `dvfs_mif`, GEN params `BIGTURBO`, ASV
   tables). Keep the file: it gives the OPP voltages for this chip.
4. **PSCI**: `dmesg | grep -i psci` (version, `OSI`, `SYSTEM_SUSPEND`).
5. **TMU state**: `busybox devmem 0x10080020 32` (CONTROL: core enable bit,
   THERM_TRIP_EN), `0x10080040` (current codes) and `0x10080000` (TRIMINFO).
6. **Idle**: is the MCT registered as broadcast clockevent
   (`cat /proc/timer_list | grep -A3 "Broadcast device"`)?

## 9. Suggested patch series (to fit the existing numbering)

| # | Patch | Depends on |
|---|---|---|
| a | `mailbox: exynos: add exynos8895 compatible` (+ binding) | — |
| b | `firmware: samsung: acpm: add exynos8895 support` (initdata 0x2850) (+ binding) | a |
| c | `clk: samsung: acpm: add exynos8895 clocks` (+ dt-bindings header) | b |
| d | `arm64: dts: exynos8895: add APM mailbox, SRAM, ACPM, ECT reservation` | a-c |
| e | `arm64: dts: exynos8895: CPU OPP tables and clocks` | d, voltages from §8.3 |
| f | `arm64: dts: exynos8895: PSCI idle states` | — (can go first) |
| g | `thermal: samsung: exynos_tmu: add exynos8895 multi-probe TMU` (+ binding) | — |
| h | `arm64: dts: exynos8895: TMU + thermal zones + cooling maps` | e, g |
| i | `arm64: dts: exynos8895: capacity-dmips-mhz, dynamic-power-coefficient` | e, measurements |
| j | `config-dreamlte.sh`: CPU_FREQ/CPU_IDLE/THERMAL/EAS options | each step |

Low risk to start with: **f** (idle) and **g** (TMU readout without
trips), then the ACPM chain a-e.

## 10. Vendor source map

| Topic | File |
|---|---|
| CPU/idle/cpufreq/thermal DT | `vendor-kernel/arch/arm64/boot/dts/exynos/exynos8895.dtsi` (cpus ~L190-310, cpufreq ~L492, acpm ~L2436, devfreq ~L2484, TMU ~L4552, cpufreq-ufc ~L5071), `exynos8895-tmu-sensor-conf.dtsi`, `exynos8895-pm-domains.dtsi` |
| cpufreq | `drivers/cpufreq/exynos-acme.c`, `exynos-ufc.c` |
| ACPM | `drivers/soc/samsung/acpm/{acpm.c,acpm_ipc.c,acpm_ipc.h,fw_header/framework.h}`, `include/soc/samsung/acpm_ipc_ctrl.h` |
| CAL / DVFS / fvmap / ECT | `drivers/soc/samsung/cal-if/{cal-if.c,acpm_dvfs.c,fvmap.c,vclk.c}`, `cal-if/exynos8895/*`, `drivers/soc/samsung/ect_parser.c`, `include/dt-bindings/clock/exynos8895.h` (ACPM_DVFS_* ids) |
| idle / CPD / SICD | `drivers/cpuidle/cpuidle-exynos64.c`, `drivers/soc/samsung/exynos-powermode.c`, `cal-if/exynos8895/pmucal_cpu_exynos8895.h`, `arch/arm64/kernel/psci.c` (custom power states) |
| suspend | `drivers/soc/samsung/exynos-pm.c` |
| thermal | `drivers/thermal/samsung/exynos_tmu.c` (`exynos8895_tmu_*`) |
| Mainline reuse | `linux/drivers/firmware/samsung/`, `drivers/mailbox/exynos-mailbox.c`, `drivers/clk/samsung/clk-acpm.c`, `arch/arm64/boot/dts/exynos/google/gs101.dtsi` (CPU OPP + ACPM pattern), `exynos850.dtsi` (mbox/SRAM nodes), `drivers/thermal/samsung/exynos_tmu.c`, `drivers/pmdomain/samsung/exynos-pm-domains.c` |
