# Handoff: Galaxy S8 (dreamlte) mainline — CPU clocks, DVFS, idle, thermal, scheduling, PM

Study file (2026-12-07), now also the work log: DVFS is done (§0.8), EAS,
thermal and idle work (§0.9, idle long run still open). §0.10 is the power
work list. **Status 2026-12-09:** power domains of unused blocks off at
boot and MIF devfreq following CPUs + GPU (patches 0048-0053) run on phone
2 (kernel #59, short test passed; long run not done). Open: long run,
display bandwidth vote / 4K30 with MIF below 1794, VTS/abox/IVA domains
(P1b), clock gating (P3), cluster power down (P4), GPU runtime PM (P5).
**§0.11 (2026-12-12): the kernel power goals K1-K10** to lower the idle
floor. Summary: on the panel the quiet floor is 1.15 W (docked on the TV
it was 3.25 W: K10, DP cost, to measure); K1 not real; K2 short runs
pass; K3 cluster power down hung the phone (patches dropped),
lead = the vendor PMU init S-Boot does not do; K4 ~0.02 W; K5 no clear
gain; K9 no direct scanout. It first recorded what
the current kernel does for the CPUs, what the vendor kernel does, what
mainline (7.4-rc5, `linux/` @ d14d00a5fea1) already has that can be reused,
and the work list to get there. It was first written from the sources only. The §8 runtime checks
were then run on the phone (2026-12-07), and **§0 records the results. Where §0
and the later sections disagree, §0 is right.**

References used: `vendor-kernel/` (Samsung 4.4, lineage-20.0, fetched with
`scripts/fetch-sources.sh --with-vendor`) and `linux/`.

## 0. Runtime findings on the phone (2026-12-07)

The phone was on kernel #29 (patches 0001-0026), with `clk_ignore_unused
pd_ignore_unused`, over ssh. All of this was done with `busybox devmem`;
no kernel change was needed. `dd`/`read()` on `/dev/mem` fail with EFAULT
for MMIO, so SRAM was dumped word by word with `devmem` (45 KB in about 30 s).

### 0.1 Boot clocks (§8 check 1)

| PLL_CON0 | Raw | M/P/S | Rate | fvmap `init_lv` |
|---|---|---|---|---|
| 0x16800120 big (M2) | 0xA1EC0312 | 492/3/2 | **1066 MHz** | lv 14 = 1066000 ✅ |
| 0x16900120 little (A53) | 0xA0F30311 | 243/3/1 | **1053 MHz** | lv 6 = 1053000 ✅ |

Both PLLs are enabled and locked (bits 31 and 29). S-Boot leaves the CPUs at
these mid levels, so without DVFS the big cluster runs at 46 % of 2314 MHz.

### 0.2 ACPM framework (§8 check 2)

`initdata` @ SRAM+0x2850 (`struct acpm_framework`): plugins 0x22F8,
num_plugins 6, ipc_channels 0x2058, num_ipc_channels 9, **ipc_ap_max 7**
(= mainline `num_chans` at +0x18 ✅), ipc_max 10, irq_max 0x17,
log_buf 0x2CD8.., ipc_base 0x28D0, total_size 0x8450, fw_size 0x2850.

Channels (72-byte `struct ipc_channel`, verified layout = mainline
`acpm_chan_shmem`):

| ch | type | qlen×mlen | ap_poll | Vendor user |
|---|---|---|---|---|
| 0 | 1 queue | 7×16 | 1 | `clock` node → cal-if → **all DVFS set_rate** |
| 1 | 1 queue | 3×16 | 1 | devfreq (MIF/INT…) |
| 2 | 1 queue | 3×16 | 1 | S2MPS17 PMIC over SPEEDY (= mainline `exynos-acpm-pmic`) |
| 3 | 2 buffer | 1×16 | 0 | ? |
| 4 | 1 queue | 3×16 | 1 | `acpm` core: plugin attach/detach |
| 5 | 2 buffer | 1×16 | 0 | `acpm_dvfs`: MIF notification **from** the APM (callback only) |
| 6 | 2 buffer | 1×16 | 0 | ? |

The 5 the old §2/§3 named was wrong. Requests go on **channel 0**, a polled
queue, so mainline's "polling only" transport is enough. The type-2 channels
with qlen 1 cannot carry AP→APM requests anyway: `(front+1) % 1 == rear`
always reads as full. All queues were at 0/0 after boot, so S-Boot never used
the IPC.

Mailbox 0x16440000 (the `exynos850-mbox` layout is right): doorbell
`INTGR0 = (1 << ch) << 16`, and the APM answer sets `INTSR1` bit ch. The
mailbox clock was on (with `clk_ignore_unused`).

### 0.3 The DVFS plugin is NOT resident: Linux must load it

The plugin table (`struct plugin`, 44 bytes: id, base_addr, acpm_ops,
plugin_ops, extern_func_mask, timer{period,multiplier}, is_attached(u8,
padded), size, stay_attached(u8, padded), fw_name):

| id | base | attached | stay | size | fw_name |
|---|---|---|---|---|---|
| 0, 1, 4, 5 | resident | 1 | 1 | — | — |
| 2 | 0x3801 | **1** | **0** | 0x5C00 | — (boot-time plugin in the shared slot) |
| 3 | 0x3801 | **0** | **1** | 0x5C00 | SRAM+0x1ED9 = `"exynos8895_acpm_dvfs.fw"` |

The vendor `plugins_init()` does this (`acpm.c`, `fs_initcall_sync`), in
table order:

1. Plugin 2 (attached, stay 0) → **detach** on ch 4.
2. Plugin 3 (not attached, stay 1) → `request_firmware(fw_name)`, copy it
   to SRAM + (base_addr & ~1) = **0x3800**, then **attach** on ch 4.

The firmware is **not** on the stock SYSTEM/vendor partition. It ships in
the kernel source: `vendor-kernel/firmware/exynos8895_acpm_dvfs.fw.ihex`
(`objcopy -I ihex -O binary` → 23552 bytes = exactly 0x5C00, md5
6b9c7bb8f0eff924d71a151d1562ea31). Lineage builds it into the kernel.

Plugin attach/detach message on ch 4, with a response:
`cmd[0] = (1<<25 attach | 1<<24 detach) | id << 26 | seq << 16`, cmd[1..3] = 0.
The reply echoes the bits: detach 2 → `0x09010000`, attach 3 → `0x0E020000`.

### 0.4 DVFS by hand: it works ✅

After detach 2, copying the plugin to 0x16503800 and attach 3, these were
sent on ch 0 (`cmd = {id | seq<<16, kHz, 0 FREQ_REQ, 0}`):

| Request | Reply cmd[1] | PLL after |
|---|---|---|
| little (id 3) 1248000 | 0x130B00 = 1248000 | 0xA0900310 → 1248 MHz ✅ |
| big (id 2) 1469000 | 0x166A48 = 1469000 | 0xA1530311 → 1469 MHz ✅ |
| back to 1053000 / 1066000 | echoed | boot values ✅ |

- The APM answers within the 100 ms the script waited; no hang, the system
  stayed fine.
- **FREQ_GET (cmd[2] = 1) returns 0**, before and after the attach. The
  vendor never uses it: `cal_dfs_get_rate()` reads the CMU (`vclk_recalc_rate`).
  So mainline `clk-acpm` needs an 8895 `get_rate` that does not use FREQ_GET.
  Either decode PLL_CON0 of 0x16800000/0x16900000 (needs those regs; simple,
  and it is the truth), or cache the last set rate and seed it from the
  PLL at probe.
- Before the attach, FREQ_GET also replied (rate 0): the framework itself
  answers on ch 0 even with no DVFS plugin.

### 0.5 fvmap: the per-chip voltages are already in SRAM

S-Boot (or boot plugin 2) has already written the fvmap at **SRAM + 0x9400**
(= 0x3800 + 0x5C00, where the vendor's `fvmap_init()` looks).
`struct fvmap_header` is 24 bytes per domain, and `o_ratevolt` points to
{kHz, µV} pairs. Values of **this** phone:

| Domain (id) | levels kHz:µV (init level in bold) |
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

The OPP voltages for the energy model come from here, so the ECT dump
(§8 check 3) is **no longer needed** for the CPUs. Notes: the little
1794-2002 MHz levels all sit at 1137.5 mV (not usable, and the vendor caps
at 1690 MHz); g3d 683-839 MHz at 625 mV looks unfilled (GPU work, later);
MIF 2093/2002 show 0 µV (not used).

### 0.6 PSCI, timer, TMU (§8 checks 4-6)

- **PSCI v0.1** ("Using PSCI v0.1 Function IDs from DT"): cpu_suspend
  0xC4000001, cpu_off 0x84000002, cpu_on 0xC4000003 (the same as the vendor DT).
  So there is no OSI, no SYSTEM_SUSPEND and no AFFINITY_INFO. The idle
  `arm,psci-suspend-param` uses the original power_state format (0x00010000
  = core power down).
- **Hotplug: cpu_off works, cpu_on afterwards fails** (cpu7 and cpu3 tried:
  `failed to come online`). The vendor uses plain PSCI too, so the cause is
  not known yet (it might be EL3 state or the PMU CPU sequencer). **Risk for
  idle C2**: core power down through cpu_suspend might also not come back.
  Test idle carefully: first one state on one CPU type, with a reboot ready.
- Broadcast clockevent: **`mct-comp` is the broadcast device** ✅ (needed for C2).
- TMU 0x10080000: TRIMINFO 0x0082970B; CONTROL 0x00000403 (core enabled,
  set up by S-Boot; also 0x10084020 = 0x403); CONTROL1 0x00050000
  (probe count field = 5); STATUS 0x0003F0B0; AVG_CON 0x00010000;
  CURRENT_TEMP 0x40=0x00022310 0x44=0x0446210F 0x48=0x00000110;
  0x10084040 = 0x0002391B. Raw codes are about 0x10F-0x123 (≈ 271-291), so
  trimming is needed to turn them into °C (TMU work, §5).

### 0.7 What this changes in the plan (§3, §9)

1. **ACPM patch (b)** needs more than an initdata offset: an 8895 hook that
   detaches stay-0 plugins and loads and attaches the stay-1 plugin from
   `request_firmware(<fw_name read from SRAM>)` over ch 4, before the clock
   device is registered. The firmware must be **built in**
   (`CONFIG_EXTRA_FIRMWARE="exynos8895_acpm_dvfs.fw"`, made from the
   vendor ihex by the build script), because ACPM probes before the rootfs.
2. **clk-acpm (c)**: an 8895 table with `mbox_chan_id = 0`; FREQ_GET does not
   work → read back from the PLL registers or cache the last set rate.
3. **Mailbox (a)**: no CMU_APM driver → the pclk must be optional for the 8895.
4. **DT (e)**: OPP voltages from §0.5.
5. Mainline `set_rate` puts `ktime_ms` in cmd[3] (the vendor sends 0). It was
   not tested with a timestamp, so test it once in the kernel.

### 0.8 Status: CPU DVFS works on hardware (2026-12-07)

Patches 0027-0030 and the config are written and build cleanly. The image
is `out/new-boot-cpufreq.img` (flashed and tested), also copied to the SD card as
`/mnt/sdlogs/new-boot-cpufreq.img` (md5 120593d6d55ba4d2679f7694a9900fb9),
ready to flash from TWRP.

| Patch | What |
|---|---|
| 0027 mailbox | `samsung,exynos8895-mbox`: Exynos850 register layout, `pclk` optional (no CMU_APM driver) |
| 0028 ACPM | `samsung,exynos8895-acpm-ipc` (initdata 0x2850, clk device `exynos8895-acpm-clk`). Plugin loader: request every "not attached, stay" plugin's file first (name read from SRAM), then detach the "attached, not stay" plugins on ch 4, copy into the slot, attach. A missing file leaves boot plugin 2 attached. A static flag stops a re-probe from reloading. Logs `plugin N detached/attached (reply 0x…)` |
| 0029 clk-acpm | 10 domains on ch 0 + `dt-bindings/clock/samsung,exynos8895-acpm.h`. `recalc_rate` for CPUCL0/1 reads the CMU (PLL_CON0 M/P/S × 26 MHz, MUX_CLK_CPUCLx_PLL at 0x1000 must be 0 = PLL, DIV_CLK_CPUCLx_CPU at 0x180c/0x1814); other domains and the switch-mux case return the last rate set. `CLK_GET_RATE_NOCACHE` |
| 0030 DT | mailbox@16440000 (SPI 39), sram@16500000 (0xb400), `firmware/power-management`, `clocks` + `operating-points-v2` on all CPUs, OPP tables with the §0.5 voltages, `clock-latency-ns` 500000 (as gs101; not measured) |

Config: `MAILBOX EXYNOS_MBOX EXYNOS_ACPM_PROTOCOL EXYNOS_ACPM_CLK
CPU_FREQ CPU_FREQ_STAT CPUFREQ_DT` + governors (schedutil default),
`PM_OPP ENERGY_MODEL`, `EXTRA_FIRMWARE="exynos8895_acpm_dvfs.fw"` from
`out/firmware/`. `build-all.sh` makes that file from the vendor ihex
(md5-checked) and needs `fetch-sources.sh --with-vendor`. **After a config
script change, move `linux/out/.config` aside** (build-all only runs the
config script when it is missing).

**Safety cap until thermal exists:** big 1807-2314 MHz and little 1690 MHz
are `turbo-mode` OPPs, so they are not used unless
`echo 1 > /sys/devices/system/cpu/cpufreq/boost`. Without boost the
maximum is big 1703 MHz and little 1456 MHz.

Not done yet: cmd[3] still carries mainline's ms timestamp (the vendor
sends 0; to check in the first test); no `capacity-dmips-mhz` or
`dynamic-power-coefficient` (EAS stays off); no idle states; no TMU.

#### Test plan for new-boot-cpufreq.img

1. `dmesg | grep -i "acpm\|plugin\|cpufreq\|mbox"`: expect `plugin 3: loading
   exynos8895_acpm_dvfs.fw (23552 bytes at 0x3800)`, `plugin 2 detached
   (reply 0x09…)`, `plugin 3 attached (reply 0x0E…)`, no timeouts.
2. `cat /sys/kernel/debug/clk/cpucl{0,1}/clk_rate` and
   `/sys/devices/system/cpu/cpufreq/policy{0,4}/{scaling_cur_freq,scaling_available_frequencies,scaling_governor}`.
   Expect policy0 = little 455000…1456000, policy4 = big 741000…1703000, schedutil.
3. Userspace governor on policy4, set 741000, 1469000, 1703000 and check
   each with `busybox devmem 0x16800120 32` (and 0x16900120 for policy0).
   If this works, the timestamp in cmd[3] is harmless.
4. Under load (`taskset -c 4 sh -c 'while :; do :; done'`), schedutil
   should go to 1703000 on policy4, then back down when idle.
   `cat .../stats/time_in_state`.
5. Boost: `echo 1 > /sys/devices/system/cpu/cpufreq/boost`, check that
   2314000 appears and works (short test only; no thermal yet), then set it back to 0.
6. If ACPM fails: the CPUs stay at the S-Boot clocks (1066/1053 MHz) and
   the system should still boot. Send the dmesg.

#### Test results (2026-12-07, kernel #30): all passed ✅

1. Boot log: `plugin 3: loading exynos8895_acpm_dvfs.fw (23552 bytes at
   0x3800)`, `plugin 2 detached (reply 0x09010000)`, `plugin 3 attached
   (reply 0x0e020000)`, the same replies as the manual test. No timeouts. All 8 CPUs online.
2. Two policies, schedutil, `cpuinfo_transition_latency` 500000. Boost
   levels are listed in `scaling_boost_frequencies`; boost is 0 at boot.
3. Userspace governor: little 455/832/1248/1456 MHz and big
   741/1066/1469/1703 MHz all match exactly in `scaling_cur_freq`,
   `cpuinfo_cur_freq`, debugfs `clk_rate` and the decoded PLL_CON0. So the
   ms timestamp in cmd[3] is harmless.
4. schedutil: idle little 455-949 / big 741-1170 MHz; one busy loop per
   cluster → little 1456, big 1703 within 1 s, back down after. A shell
   loop on a big core: 4.52 s at 741 MHz, 1.97 s at 1703 MHz (×2.29, clock
   ratio ×2.30), 1.41 s at 2314 MHz. The CPU really runs at those clocks.
5. Boost on: little 1690 and big 2314 MHz match the PLL. **Turning boost
   off leaves `scaling_max_freq`/`cpuinfo_max_freq` showing the boost
   values**, but the governor still stops at 1703 MHz (cpufreq skips the
   boost entries). It's only the sysfs value; write the old max back
   (`1456000` policy0, `1703000` policy1) or reboot.

**CPU numbering (correction):** Linux's logical numbers are not the DT
labels. The boot CPU (A53, MPIDR 0x100) is cpu0. The rest follow DT order,
which lists the M2 cores first. So **policy0 = little = cpu0,5,6,7**
(`CPU part 0xd03`) and **policy1 = big = cpu1-4** (`CPU part 0x001`). The
DT labels `cpu0`…`cpu7` and "cpu4-7" in this document mean DT nodes, not
logical CPUs. Use cpu1 (not cpu4) for big-core `taskset` tests.

Next: EAS, TMU + thermal zones, idle states: done in §0.9 (to test).
Then MIF devfreq.

### 0.9 EAS, thermal and idle: patches 0031-0035 (2026-12-07; EAS + thermal ✅, idle on, short test only: long run TODO)

#### EAS numbers (patch 0032), measured on the phone

`capacity-dmips-mhz`: a static CoreMark (eembc/coremark, cross-built with
`-O2 -static`, copied to `/tmp` on the phone) pinned to cpu5 (A53) and cpu2
(M2), userspace governor, both clusters at fixed clocks:

| Clocks | A53 it/s | per MHz | M2 it/s | per MHz |
|---|---|---|---|---|
| 1053 / 1066 MHz | 3488 | 3.31 | 5989 | 5.62 |
| 1456 / 1703 MHz | 4820 | 3.31 | 9653 | 5.67 |

The A53 is 0.587 of an M2 per MHz, so **M2 = 1024, A53 = 601**. Cross-checks
at the same clocks: a shell loop gives 0.54 and gzip -6 gives 0.71 (gzip is
partly memory-bound, which narrows the gap). Resulting capacities: big 1024
at 2314 MHz, little 601 × 1690/2314 ≈ 439.

`dynamic-power-coefficient`: P = I × V from the vendor DT `current` lists
(µA per core per OPP, §2) and the fvmap voltages (§0.5), then a
least-squares fit of P = C × f × V² (relative error): **A53 24, M2 131**
µW/MHz/V². The per-OPP C goes from 21.5 to 33.5 (A53) and 122 to 157 (M2),
because the vendor currents rise faster at the top than this chip's voltages.
Check: at about equal capacity (A53 1456 MHz vs M2 858 MHz, both ≈ 380), the
A53 uses 38 mW and the M2 45 mW, so EAS should prefer the little cores for
small tasks.

#### TMU (patch 0031): what S-Boot leaves and how the driver reads it

Register dump at runtime (kernel #30):

| | TMU_TOP 0x10080000 | TMU_SUB 0x10084000 |
|---|---|---|
| CONTROL1 NUM_PROBE | 5 → **6 probes** | 6 → **7 probes** |
| TRIMINFO0 | 0x0082970B | 0x0082A516 |
| bit 23 (calib type) | 1 = two-point | 1 = two-point |
| error1 (25 °C) / error2 (85 °C) | 267-270 / 331 | 278-279 / 338-339 |
| CONTROL | 0x403 (core on, slope 4, vref 0, trip mode 0, THERM_TRIP_EN 0) | 0x403 |
| AVG_CON | 0x00010000 (TRIMINFO2 avg_sel = 1) | 0x00010016 (avg 4 + DEM) |
| Threshold regs 0x50-0x6c | set by S-Boot (0x14F-0x177) | same |
| INTEN | 0 | 0 |

The vref and slope that S-Boot sets match the vendor `exynos8895_tmu_control()`
values computed from the fuses. Only the noise-cancel trip mode, the interrupts
and the hardware trip are off. So **the driver only reads**: it turns the core
on (vref/slope from the fuses) only if CONTROL bit 0 is 0, and writes nothing
otherwise. All probes read about 38-40 °C (docked, charging).

- Codes: probe 0-1 in 0x40 (bits 0-8, 9-17), probes 2-4 in 0x44, 5-7 in 0x48.
- T = 25 + (code − error1) × 60 / (error2 − error1) °C, using the probe's own
  TRIMINFO (0x0 + 4 × probe). Fallbacks: error1 = 0 → 55, one-point;
  error2 ≤ error1 → one-point.
- One thermal sensor per probe (`#thermal-sensor-cells = <1>`); a probe
  without a zone is skipped. The probe logs `probe N: trim e1/e2, code C = T mC`
  for every probe, then `N probes, two-point trimming, K thermal zones`.
- Not done: threshold interrupts (zones are polled: 1 s, 100 ms while
  throttling) and the hardware trip (vendor: THERM_TRIP_EN with the 115 °C
  "hot" trip in rising level 7, per probe). Thermal emulation works through
  the core (`emul_temp`), with no driver support.

#### Thermal zones (patch 0033)

| Zone | Sensor | Passive (hyst 5 °C) | Critical | Cools |
|---|---|---|---|---|
| big0 | TOP probe 0 | 83 °C (vendor) | 110 °C | big (`&cpu4` = policy1) |
| big1-big4 | TOP probes 2-5 | 103 °C | 115 °C | big |
| little | TOP probe 1 | 86 °C | 110 °C | little (`&cpu0` = policy0) |
| gpu | SUB probe 0 | — | 110 °C | (no GPU driver) |
| isp0, isp1 | SUB probes 1, 2 | — | 110 °C | — |

The big1-4 numbers follow the vendor "balance" mode, which subtracts 20 °C
from every big probe except 0 before taking the max. If those probes really
read the same as probe 0, big0 throttles first anyway. SUB probes 3-6 have no
zone (unknown use). Governor step_wise. All CPU nodes have `#cooling-cells`.
The `turbo-mode` flags are gone: **the full range (little 1690, big 2314
MHz) is used by default**, and there is no `cpufreq/boost` file anymore.

#### Idle (patch 0034)

`idle-states` with `cpu-sleep-little` (entry/exit/residency 35/90/750 µs)
and `cpu-sleep-big` (30/75/2000 µs), `arm,psci-suspend-param = 0x00010000`
(core power down, original format, PSCI v0.1), `local-timer-stop` (the MCT
is the broadcast device, §0.6). Config `CPU_IDLE`, menu + TEO governors,
`ARM_PSCI_CPUIDLE`. Risk: §0.6 found that CPU_ON after CPU_OFF fails, and core
power down comes back through a different path (the wake-up interrupt, not
CPU_ON). The vendor uses this state, but it has never run under mainline.

#### Images (both copied to `/mnt/sdlogs/` on the phone)

| Image | md5 | Contents |
|---|---|---|
| `out/new-boot-cpu-a-thermal.img` | e0ef208c0f40705e3be7facbd2045113 | patches 0001-0034, `CPU_IDLE` off (DT idle nodes unused) |
| `out/new-boot-cpu-b-idle.img` | 832294bd2b247c92ad803e9e69551824 | patches 0001-0034, full `config-dreamlte.sh` (idle on) |

Flash **A first**. Go to B only if A passes, so an idle failure can't hide a
thermal result.

#### Test plan, image A (EAS + thermal)

1. **Before any load:** `ls /sys/class/thermal/` must show 9 `thermal_zone*`
   and 2 `cooling_device*` (type `cpufreq-cpu0`, `cpufreq-cpu1`).
   **If the zones are missing, throttling is off while 2314 MHz is
   allowed**: cap by hand right away
   (`echo 1703000 > /sys/devices/system/cpu/cpufreq/policy1/scaling_max_freq`,
   `echo 1456000 > .../policy0/scaling_max_freq`) and send the dmesg.
2. `dmesg | grep -i "tmu\|thermal\|energy\|EAS\|sched_energy"`: 6 + 7
   `probe N:` lines with sane values (30-45 °C), `6 probes ... 6 thermal
   zones` (TOP) and `7 probes ... 3 thermal zones` (SUB).
3. `for z in /sys/class/thermal/thermal_zone*; do echo $(cat $z/type) $(cat $z/temp); done`
   - values in m°C, all close to each other at idle.
4. EAS: `cat /sys/devices/system/cpu/cpu*/cpu_capacity` → cpu0,5,6,7 ≈ 439,
   cpu1-4 = 1024. `cat /proc/sys/kernel/sched_energy_aware` = 1.
   `ls /sys/kernel/debug/energy_model/` → cpu0 and cpu1 perf domains, with
   the power per OPP.
5. `cat /sys/devices/system/cpu/cpufreq/policy*/scaling_max_freq`: 1690000
   and 2314000.
6. Throttling without heat: `echo 90000 > /sys/class/thermal/thermal_zoneN/emul_temp`
   on the big0 zone. The policy1 `scaling_max_freq` (or
   `cooling_device*/cur_state`) should step down within about 1 s. With
   `echo 0 > emul_temp` it should come back. Do the same with the little zone
   at 90000. Don't emulate ≥ 110000: that is the critical trip and the phone
   powers off.
7. Real load: 4 busy loops on the big cores
   (`for c in 1 2 3 4; do taskset -c $c sh -c 'while :; do :; done' & done`)
   while watching the zone temperatures every second for 2-5 minutes. Watch
   whether big1-4 read higher than big0 (this tests the "balance" assumption)
   and whether the clock steps down at 83 °C. Then `kill %1 %2 %3 %4`.
8. EAS placement: with one small periodic task the A53s should stay busy
   and the M2 cores idle (`top`, or `/proc/stat` per CPU).

#### Test results, image A (2026-12-07, kernel #32): all passed ✅

1. 9 thermal zones (`big0`, `little`, `big1-4`, `gpu`, `isp0/1`), cooling
   devices `cpufreq-cpu0` (9 states) and `cpufreq-cpu1` (13 states), all
   zones 40-42 °C at idle. Max freq 1690000 / 2314000, step_wise.
2. Boot log: TOP `6 probes, two-point trimming, 6 thermal zones`, SUB
   `7 probes ... 3 thermal zones`, all probes 37.6-39.8 °C. (The only stack
   trace in the log is the old brcmfmac first probe before the rootfs,
   which the rebind service handles.)
3. EAS: `cpu_capacity` little 438, big 1024; `sched_energy_aware` = 1;
   energy model perf domains cpu0 (0,5-7) and cpu1 (1-4), none inefficient.
   Little 1690 MHz = 45.7 mW, big 2314 MHz = 291.7 mW per core.
4. Emulation: `emul_temp` 90 °C on big0 → cooling state 1 (max 2158 MHz)
   within 0.5 s, back to 2314 MHz at once after `emul_temp` 0. Little at
   90 °C → max 1456 MHz. big2 at 105 °C throttles the big cluster too. One
   step only: step_wise adds a state only while the temperature rises, and
   an emulated value is flat.
5. **Real load, 4 busy loops on the big cores at 2314 MHz:**
   - It heats very fast: 40 → 100 °C on the core probes in 20 s.
   - **big1-4 read about 20 °C above big0** (101 vs 79 °C), which confirms
     the vendor "balance" offset. So the **103 °C trip on the core probes
     fires first**; big0 (83 °C) stays at about 80 °C.
   - Over 3 minutes it settled at **2002-2158 MHz** (cooling state 1-2),
     with the core probes at 93-98 °C and a peak of 105 °C. The critical
     trips never fired. Docked, no case.
   - After the load stopped: 54 °C after 15 s, cooling state 0.
6. Placement: a light periodic shell task (unpinned) ran on cpu0 and cpu7
   (little) in 40 of 40 samples, and a busy loop moved to cpu2 (big).

Possible tuning later: interrupts instead of polling, power_allocator
(the energy model exists now), the hardware trip.

#### Image B result: hangs at boot ❌ → patch 0035, image B2

`new-boot-cpu-b-idle.img` stops after uniLoader's "booting the kernel",
before the screen console. Image A, with the same DT and only `CPU_IDLE`
off, boots, so the idle state hangs the boot.

Cause (vendor `exynos-powermode.c` + `cal-if/exynos8895/pmucal_cpu_exynos8895.h`):
Samsung's EL3 does not power the core down in PSCI CPU_SUSPEND by itself.
Before the call the vendor runs `cal_cpu_disable(phycpu)`, and after it
`cal_cpu_enable(phycpu)`, with phycpu = MPIDR aff1 << 2 | aff0 (0-3 big,
4-7 little):

| Step | Register | Off (before PSCI) | On (after) |
|---|---|---|---|
| PMU core config | 0x16480000 + 0x2000 + 0x80 × n, bits [3:0] | 0 | 0xF |
| Big droop detector (n < 4) | 0x16840000 + 0x400 × n, bit 0 | 0 (before the PMU write) | 1 (after) |

Hotplug uses the same pair (CPU_DYING → disable, CPU_STARTING → enable),
which most likely also explains §0.6: CPU_OFF never really powered the core
off, so CPU_ON has nothing to power up.

**Patch 0035** (`drivers/soc/samsung/exynos8895-cpupm.c`,
`CONFIG_EXYNOS8895_CPUPM`, arch_initcall, only on `samsung,exynos8895`):
a CPU PM notifier. CPU_PM_ENTER does the "off" column; CPU_PM_EXIT and
CPU_PM_ENTER_FAILED do the "on" column. cpuidle-psci calls `cpu_pm_enter()`
on the idling CPU with interrupts off, right before the PSCI call. At init
it logs `exynos8895-cpupm: cpuN = core n, config 0x… status 0x…` for every
CPU. Hotplug is not handled: it needs the write right before CPU_OFF,
because a core whose config is 0 powers off at its next WFI.

Image **`out/new-boot-cpu-b2-idle.img`** (md5 823b9de2df87cad3ffccd07cdeee95c7):
patches 0001-0035, idle on. Before flashing it, boot A again and check
on the phone that every online CPU reads config 0xF (devmem
0x16482000 + 0x80 × n) and that the DD registers at 0x16840000 + 0x400 × n
have bit 0 set. Then copy B2 to the SD card.

#### Image B2 result: also hangs ❌ → B3

B2 (0035 first version: PMU core config + big droop detectors) hung the
same way. PMU registers read on image A:

| Register | Value | Vendor running state |
|---|---|---|
| CPUn_CONFIGURATION 0x2000 + 0x80n, n = 0-7 | 0x8000000F (all) | 0xF ✅ addresses right |
| CPUn_STATUS +4 | 0x0007000F / 0x1007000F | — |
| DD_DA_INPUT_0 0x16840000 + 0x400n, n = 0-4 | **0** (all) | 1 (vendor `cpu_enable` sets it) |
| CLUSTER0 (big) CPUSEQUENCER_OPTION 0x2488 | **0x1001: bit 0 = 1** | 0 (vendor `cluster_enable` at boot) |
| CLUSTER1 (little) CPUSEQUENCER_OPTION 0x24A8 | 0 | 0 |
| EMBEDDED_CMU_CPUCL0_SYS_PWR_REG 0x1438 | 0xFFFFFFF0 (= `cluster0_off` value) | — |
| 0x1384 / 0x13F8 / 0x14B8 | 0xFFFFFFFF / 3 / 1 (= `cluster0_off` values) | — |
| 0x3C20/24, 0x45C0/C4 (`cluster0_on`) | 1 / 1 | 1 |

**S-Boot leaves the big cluster armed for cluster power down.** As soon as
all four big cores power down in idle (early in boot, with little to do),
the PMU most likely cut the whole cluster with its L2. The firmware had
only been asked for a core-level suspend, so it hadn't cleaned the cache,
which would explain the hang. The vendor clears the bit when the first core of a
cluster comes online and sets it only around its own CPD sequence.

**0035, second version (image B3, `out/new-boot-cpu-b3-idle.img`, md5
99c2d644fb613f505cf5e5b40b06c8f1, on the SD card):**
- At init, clear bit 0 of both CPUSEQUENCER_OPTION registers (logged:
  `cluster N sequencer option 0x…, cluster power down off`).
- CPU PM notifier: PMU core config only. No droop detector writes: S-Boot
  leaves them at 0, which is already the vendor's "off" value.
- **Bring-up safety:** a late initcall marks every idle state above WFI as
  disabled by the user on every CPU (`idle states disabled on 8 CPUs`).
  Until it has run, the notifier refuses the power down (NOTIFY_BAD), so
  the boot cannot hang in idle. `exynos8895_cpupm.idle=1` on the cmdline
  skips this once idle is known to work.

#### Test plan, image B3

1. Boot: `dmesg | grep cpupm` shows the 8 CPU lines, the 2 cluster lines
   (big option 0x1001 before clearing) and `idle states disabled`.
   `cat /sys/devices/system/cpu/cpu*/cpuidle/state1/disable` = all 1.
2. Read 0x16482488 back: bit 0 = 0.
3. Enable step by step, checking ssh and `state1/usage` after each:
   one little core (cpu5), then all little cores (0,5,6,7), then one big
   core (cpu1), then all big cores (1-4: this is the case that hung before).
4. Then the stability test below.

#### Image B3 results: boots, idle works, but freezes after a while ❌ → B4

- Boot log as planned: big sequencer option 0x1001 cleared (now 0x1000),
  little 0; `idle states disabled on 8 CPUs`; driver `psci_idle`, menu.
- Enabling one CPU at a time: little cpu5, then all little, then all big,
  then all 8. Every core enters and leaves the state (usage grows, time ≈
  the whole sleep). One big core alone did > 100 round trips. Traced
  while it idles: config 0x80000000, status 0x104C0000 (core off), back
  to 0xF on wake.
- 10 rounds of short pinned tasks on all 8 CPUs: OK, no RCU stall or oops.
- **But the phone froze hard twice with idle on several CPUs**: once
  right after enabling cpu1 with all little cores already on, once about
  a minute after the test above while sitting idle. Nothing in pstore
  (ramoops), ping dead. Intermittent: the same configuration worked
  for a while.

PMU registers on B3 against the vendor's one-time `pmucal_lpm_init`
(pmucal_system_exynos8895.h):

| Register | B3 (S-Boot) | Vendor init |
|---|---|---|
| CENTRAL_SEQ_CONFIGURATION 0x200 / MIF 0x240 | 0x00010000 / 0x00010000 (bit 16 = 1: not armed) | — (cleared only in its SICD enter) |
| CLUSTERc_NONCPU_OPTION 0x2408 / 0x2428 [13:8] | 0x1F20 / 0x1F60 | 0x1F ✅ |
| **CLUSTERc_L2_OPTION 0x2608 / 0x2628** | **0 / 0** | bit 17 = 0, **bit 16 = 1** |
| **CPUn_OPTION 0x2008 + 0x80n** | **0x1001019F** (boot core 0x0101019F) | [5:0] = 0x1F, **bit 12 = 0**, bit 28 = 1 |
| UP_SCHEDULER 0x120 | 0 | 3 (not CPU-related, not changed) |
| TOP_PWR(_MIF)_OPTION 0x2C48/0x2CC8 | 1 | bits 31:30 = 3 (not changed) |

**Image B4** (`out/new-boot-cpu-b4-idle.img`, md5
6154b5522423730cb9a396ad62a8402a, on the SD card): 0035 also applies the
CPU-related part of `pmucal_lpm_init` at init (CPUn_OPTION, NONCPU_OPTION,
L2_OPTION), logging each register before → after
(`exynos8895-cpupm: cpu option (0x2008): 0x1001019f -> 0x1000019f` …), and
logs the central sequencers. Idle still starts disabled. Test: same
step-by-step enabling, then the 5-minute soak with all CPUs on.

#### Image B4 results (kernel #35): no freeze so far, not proven

- Boot log: central and MIF sequencers 0x00010000 (not armed). Changed:
  big cluster sequencer option 0x1001 → 0x1000, **L2_OPTION 0 → 0x10000
  on both clusters**, boot core CPU option 0x0101019F → 0x1101019F. The
  other CPU options were already 0x1001019F (bits 28/16 set, **bit 12 was
  never set**: the B3 table above misread it). NONCPU options unchanged.
- Step-by-step enabling (cpu5; 0,6,7; 1; 2-4) passed, including "all
  little + cpu1", which froze B3.
- Soak with all 8 CPUs idling: 140 s, about 15,000 idle entries, a burst of
  pinned tasks on all CPUs and a 100 MB UFS read every 60 s (≈ 200 MB/s).
  No freeze. B3 froze about 60 s into the same setup. The test was stopped
  there, so this is an improvement, not proof.
- **Idle is now on from boot**: `config-dreamlte.sh` puts
  `exynos8895_cpupm.idle=1` in CONFIG_CMDLINE (2026-12-07, after the B4
  test). The boot path with idle on from the start has not been booted
  yet: the next image is the first.
- **TODO: a long test run** (several hours, including overnight idle with
  Wi-Fi up), plus a power measurement. If it freezes, remove
  `exynos8895_cpupm.idle=1`: idle then starts disabled and can be enabled
  per CPU at runtime
  (`for f in /sys/devices/system/cpu/cpu*/cpuidle/state1/disable; do echo 0 > $f; done`).
- If it freezes again: the remaining differences from the vendor's
  `pmucal_lpm_init` are system-level (UP_SCHEDULER 0x120 = 0 vs 3, TOP_PWR
  options bits 31:30, the HCHGEN clock muxes, the transition and duration
  registers), not changed yet.

#### Test plan, image B2/B3 (A + idle + 0035)

1. Boot to login over Wi-Fi/USB. If it hangs, reflash A and report how
   far it got.
2. `cat /sys/devices/system/cpu/cpuidle/current_driver` = `psci_idle`;
   `grep . /sys/devices/system/cpu/cpu*/cpuidle/state1/{name,usage,time}`:
   usage and time grow on every CPU.
3. Stability for about 30 min with Wi-Fi ssh traffic, USB NCM and a UFS
   `dd` read, then a few minutes idle. No RCU stall or watchdog in dmesg.
4. `cat /proc/timer_list | grep -A3 "Broadcast device"`: MCT with an
   `event_handler` of `tick_handle_oneshot_broadcast`.
5. If a CPU type misbehaves, disable its state at runtime
   (`echo 1 > /sys/devices/system/cpu/cpuN/cpuidle/state1/disable`) to see
   which cluster it is.

### 0.10 Power work list (2026-12-09): why the docked phone runs hot

Trigger: the kiosk (Firefox on the TV, software rendering, 30 fps) froze
the phone after about 2 h on the HDMI adapter. The big cores read 80-92 °C
under that load and already sit at their first throttle trip (83 °C, big
max 2314 → 2002 MHz). The TMU already reads **60-69 °C at boot**, before any
load. Besides Firefox (its own topic, not tracked here), the kernel leaves a
lot on that Android turns off. Read on the phone (kernel with 0001-0047,
`clk_ignore_unused pd_ignore_unused exynos8895_cpupm.idle=1`):

| What | State on the phone (2026-12-09) | Vendor |
|---|---|---|
| PMU power domains | **all 15 on** (CONFIGURATION 0xF, STATUS 0x3000F): abox, cam, dbg, dcam, dpu0, dpu1, dsp, g2d, g3d, isphq, isplp, iva, mfc, srdz, vpu. No PD driver, no `power-domains` in DT, `pd_ignore_unused` | genpd turns off every domain nobody uses |
| CMU auto clock gating | `CMU_CONTROLLER_OPTION` (+0x800) bit 28 = 1 on **all 33 CMUs**; bit 29 (power management) only on APM, BUS1, BUSC, CMU(TOP), CORE, MIF0-3, PERIS | same bits; plus per-gate Q-channel (`QCH_CON_*`) and `BUS_COMPONENT_DRCG_EN` in the sysregs |
| Unused gate clocks | `clk_ignore_unused`: 161 of 487 clocks in `clk_summary` have a rate, nothing gates those without a consumer | gated |
| MIF / INT bus DVFS | none. **`clk_rate` of the ACPM `mif` and `int` clocks reads 0** (cpucl0 reads 1937 MHz fine) | devfreq MIF 421-2093 MHz (boot 1794), INT 107-667 MHz, CPU→MIF minimum tables |
| CPU idle | per-core power down (state1) on all 8 CPUs, shallow only | + big-cluster power down (CPD), SICD |
| GPU | Panfrost, devfreq 260-546 MHz, sits at 260 MHz idle, domain always on | runtime PM turns pd_g3d off when idle |

Measuring: there is no input power meter, but the fuel gauge's
`current_now` measures the battery side. To see the system draw, hold the
charger off and the input low for the test, so the battery carries the load:
```sh
B=/sys/class/power_supply/max77865-battery; C=/sys/class/power_supply/max77865-charger
echo inhibit-charge > $B/charge_behaviour; echo 100000 > $C/input_current_limit
for i in $(seq 10); do sleep 3; cat $B/current_now; done   # average, negative = draw
echo auto > $B/charge_behaviour; echo 1800000 > $C/input_current_limit
```
Compare averages before/after each change (same load, same screen state), plus
the TMU zones after a few minutes. Firefox makes the load noisy: use long
averages or a quiet desktop. Keep each run ≤60 s.

Work list, cheapest first:

| # | Step | How | Risk |
|---|---|---|---|
| P0 | Baseline | the method above, three states: kiosk on, sway idle, console only | none |
| P1 | **Turn off unused power domains** — done: patch 0048 | First at runtime: write 0 to CONFIGURATION, wait for STATUS[3:0] = 0, leaves before parents (dcam → srdz → isplp → isphq → cam; dsp, g2d, mfc, vpu alone). Then DT: `samsung,exynos5433-pd` nodes (mainline `exynos-pm-domains.c` already does exactly the vendor's 9 plain sequences: write 0xF/0, poll +4) with the vendor parent links, and drop `pd_ignore_unused` from CMDLINE: genpd then powers off every described domain without consumers at `late_initcall_sync`. **Describe only unused domains**: leave dpu0/dpu1 (display, in use) and g3d out of DT until they have consumers, or genpd turns them off under the display/GPU | low: nothing in Linux touches these blocks. A bus access to a powered-off block hangs the bus (no CMU driver exists for them, so `clk_summary` does not read them) |
| P1b | iva, abox | iva_off first stops the VMCU (`0x136D0028` bit 0 = 0, then `0x136D0000` bit 0 = 0); abox_off first sets `ABOX_CA7_OPTION` (PMU 0x2528) bit 16. Needs a small pd variant or a one-shot quirk | medium |
| P1c | dbg | CoreSight; vendor keeps it `disabled` (unmanaged). Leave on unless debug is never needed | — |
| P2 | MIF/INT bus DVFS — MIF done: patches 0049-0053; INT follows through the APM constraint | first find why ACPM FREQ_GET returns 0 for mif/int (does the APM need a DVFS init for those domains, like the vendor `exynos_devfreq` probe sends?). Then devfreq on the ACPM `mif` clock with the vendor OPPs (ECT/fvmap), `passive` governor following cpufreq (vendor `mif-perf` tables), INT the same | medium: memory too slow = display underruns (DECON reads the framebuffer from DRAM; 4K30 on DP needs the most bandwidth) |
| P3 | Clock gating | check per-gate state first: the CMUs already have auto gating on, so dropping `clk_ignore_unused` may gain little. Read `CLK_CON_GAT_*` (manual vs auto bits) for the mainline CMUs (TOP, PERIS, PERIC0/1, FSYS0/1) and the vendor `QCH_CON_*` / `BUS_COMPONENT_DRCG_EN`. Mainline has `auto_clock_gate` + `drcg_offset` support in `clk.c` (gs101, 5515). Then test without `clk_ignore_unused`: everything a driver uses must claim its clocks (DP pclk does; check UFS, SD, USB, Wi-Fi PCIe, DECON) | medium: an unclaimed clock gated = a dead device or bus hang |
| P4 | Idle soak + big-cluster power down | finish the §0.9 long run first. Then CPD (§2 "CPU idle states"): `CLUSTERn_CPUSEQUENCER_OPTION` bit 0 + PSCI 0x01000000 from the last big core | medium-high (the B2/B3 hangs) |
| P5 | GPU off when idle | HANDOFF-GPU G3c: pd_g3d with the PLL steps (g3d_off writes 0x13800100/0x140/0x148), runtime PM in Panfrost | medium |

P1 is the first step: no new driver, the largest silicon blocks (camera
ISP chain, DSP, IVA, VPU, MFC) and an easy runtime test.

#### P0/P1 first results (2026-12-09, at runtime with /dev/mem, kiosk running)

Script: write CONFIGURATION, poll STATUS[3:0] for up to 100 ms, order
dcam, srdz, isplp, isphq, cam, dsp, g2d, mfc, vpu (reverse to power on).

| State | Battery current (avg of 12 × 2 s, input held at 100 mA) |
|---|---|
| baseline, all on | −1530 mA at 3.68 V (≈ 5.6 W from the battery, ≈ 6 W in all) |
| 9 domains off | −1616 mA |
| back on | −1551 mA |
| (off attempt that failed, see below: still on) | −1492 mA |

- **The first power-off from S-Boot's state works**: all 9 went to STATUS
  0x001C0000 at once, no dmesg noise, the system kept running.
- **No difference visible under the kiosk load**: the spread with Firefox
  running is about ±100 mA, larger than any change. The saving of these
  domains is below ~0.4 W here, probably because their clocks were already
  auto-gated (bit 28 on every CMU) and only leakage was left. Still to
  measure on a quiet system (sway idle / console), where 0.1-0.3 W would
  show. The kiosk heat is the CPU (Firefox) and whatever P2/P3 find, not
  these domains.
- **Power on → off again fails**: after switching them back on (0xF,
  STATUS 0x0009000F), a second power-off times out and stays at 0x0009000F
  (sequencer stuck in the power-down request). Put back to 0xF, the system
  is fine. So power-on leaves the block in a state (reset CMU defaults:
  Q-channels / bus LPI handshake not answering) that blocks the next
  power-down. The vendor `*_on`/`*_save` sequences restore the CMU
  registers (QCH_CON_*, CONTROLLER_OPTION, DRCG) on every power-on, which
  is probably what makes the cycle work. For P1 as planned (genpd turns
  unused domains off once at boot) this does not matter; any domain that
  later gets a consumer (MFC, G3D) needs that restore before runtime PM.
- Because of the small gain, P2 (bus DVFS) and P3 (per-gate state) move
  ahead of the P1 DT work in priority; P1 stays cheap to do anyway.

#### P2 research: MIF DVFS through ACPM works by hand (2026-12-09)

Tools: `scripts/acpm-tool.py` (ACPM by hand through /dev/mem: `regs`,
`chans`, `send`, `mif-init`, `mif KHZ`) and `scripts/ect-parse.py`.
`busybox` is not part of the rootfs: copy the workspace's `busybox/busybox`
to `/usr/local/bin/` when `devmem` is needed.

**ECT found.** It ships inside S-Boot on the boot LUN `/dev/sdb` ("PARA",
version 003j, 44904 bytes at byte 285696; blocks PLL, DVFS, ASV, GEN,
NEWTIME, THERMAL, MINLOCK). No reserved-memory dump needed (§8 check 3 is
done this way). `ect-parse.py` prints any DVFS domain and the MINLOCK tables:

| MIF kHz | PLL_MIF (0x16000100) | CMU_TOP regs (ECT dvfs_mif list) | MINLOCK INT min |
|---|---|---|---|
| 2093000, 2002000 | idx 0, 1 | — | 400000 (fvmap 0 µV: not used) |
| **1794000** (boot) | idx 2: M=414 P=3 → 3588 MHz | PLL_SHARED1 0x140, CORE_BUS mux 0x1034 = 1, div 0x1834 = 0 | 400000 |
| 1540000 / 1352000 | idx 3 / 4 | mux 2 / 3 | 267000 |
| 1014000 | idx 5 | mux 4 | 107000 |
| 845000 … 208000 | **PLL off** (DDR from the switch clock, PLL_SHARED1 retuned) | mux 5, top idx 6…11 | 107000 |

MINLOCK also has big-CPU → MIF minimums (2808 MHz → 845, 2704-1469 →
676, 1261 → 546, ≤1170 → 208 MHz) and G3D → INT ones. The `mif-perf`
numbers in §2 (big 2314 → MIF 1794) are from the vendor DT's cpufreq node,
the ECT asks much less.

**The sequence that works** (cpufreq held on the userspace governor while
sending on ch 0, see the tool's docstring):

1. Channel 1, once: per MIF level `{level, kHz, DATA_INIT 5, INT min}` for
   1794000 … 208000 (10 levels), then `{10, 1794000, 5, SET_CONST 1}`
   (vendor `exynos8895_mif_constraint_parse`). Every reply: `0x003f0000, kHz`.
2. Channel 0: `{0 (MIF), kHz, FREQ_REQ 0, 0}` = the same request as the CPUs.
   Reply echoes the rate. FREQ_GET still answers 0: read the CMU (table above).

Not tested: step 2 without step 1.

| MIF | PLL_MIF | PLL_SHARED1 | Battery current, kiosk, CPUs pinned | TV (DP 1080p) |
|---|---|---|---|---|
| 1794 MHz (control) | 3588 MHz | 1866 MHz | −1335 mA | ok |
| 1540 MHz | 3078 MHz | 1866 MHz (stable bit clear) | — | ok |
| 845 MHz | off | 1690 MHz | −1315 mA | ok |
| 421 MHz | off | 842 MHz | −1235 mA (temps 1-3 °C lower) | ok |

Every switch went back to 1794 MHz cleanly, and no dmesg message. Results:

- **MIF scaling is worth ~0.35 W at the floor under the kiosk load**, less
  than hoped (the kiosk is CPU-bound). Probably more at idle (not measured).
- **Pinning cpufreq (userspace governor at the current rate) alone took
  ~200 mA off** compared with schedutil (−1335 vs −1530…−1616 mA). schedutil
  pushes the big cores to high OPPs for Firefox: a big-core frequency cap
  in kiosk mode is the bigger, cheaper win.

Kernel plan for P2:

1. clk-acpm: MIF/INT readback from the CMU (PLL_MIF on, else the switch
   path) or cache the last set rate, so `clk_get_rate` is not 0.
2. A small driver (or an ACPM client in clk-acpm's probe) sends the ch-1
   table once. Values from DT (an OPP table with `opp-peak-kBps` or a
   custom `samsung,int-min-khz` per OPP) instead of parsing the ECT in the
   kernel.
3. devfreq: mainline `exynos-bus` (`samsung,exynos-bus`) on the ACPM `mif`
   clock + OPP table 208-1794 MHz. Governor: `simple_ondemand` with PPMU
   (`samsung,exynos-ppmu-v2` devfreq-event, addresses from the vendor
   `um_list`), or passive on cpufreq via `required-opps` (MINLOCK table).
   Plus a floor while DP runs at 4K (not tested below 1794 MHz at 4K30).
4. INT the same way later (it follows the MIF constraint in the APM now).

#### More runtime findings (2026-12-09)

- **Modem (CP) is already off**: PMU `CP_STAT` (0x16480038) = 1
  (CP_PWRDN_DONE). `CP_CTRL_NS` cannot be read from Linux (secure).
- **VTS** (voice trigger, PMU 0x41A0) was a 16th domain left on. **VTS, abox
  and IVA power off fine** with the vendor pre-steps, from S-Boot's state:
  VTS: `MUX_CLK_VTS_CMUREF` (0x14001000) bit 0 = 0 (it already was), wait
  bit 16; abox: `ABOX_CA7_OPTION` (PMU 0x2528) bit 16 = 1; IVA: VMCU_CTRL
  (0x136D0028) bit 0 = 0, then 0x136D0000 bit 0 = 0 (they were 3 and 5).
  Each then reached STATUS 0x001C0000; the kiosk kept running. These need a
  small pd variant or a one-time quirk before they can go into DT (P1b).
- **Clock survey (P3)**: 179 gate clocks are hardware-enabled with no
  consumer: CMU_TOP 54, PERIC1 37, PERIS 26, FSYS1 23, FSYS0 22, PERIC0 16.
  Many feed devices that work today without claiming their clocks (UFS,
  PCIe Wi-Fi, SD, DP, USIs), so dropping `clk_ignore_unused` would gate live
  hardware; with CMU auto gating on, the gain is small. Low priority.
- **Core idle under the kiosk load**: idle disabled −1386 mA, enabled
  −1421 mA: no difference while the cores are busy, as expected. The
  value of idle (and of CPD) is when the phone is quiet; not measured.

#### Kernel patches 0048-0053 (2026-12-09, booted on phone 2: kernel #59)

| Patch | What |
|---|---|
| 0048 | DT: `samsung,exynos5433-pd` nodes for cam, isphq, isplp, srdz, dcam (parent chain as the vendor), dsp, g2d, mfc, vpu |
| 0049 | ACPM DVFS op `set_constraint_table` (channel 1, DATA_INIT/SET_CONST); clk-acpm sends the MIF table at probe, reads MIF back (PLL_MIF / 2, else the last rate set) and seeds the last rate from the hardware |
| 0050 | exynos-bus: `samsung,cpufreq-parent` = passive governor with cpufreq as parent |
| 0051 | DT: MIF OPP table 421-1794 MHz, `bus-mif` node, `required-opps` on every CPU OPP (big ≤1170 → 421, 1261 → 546, ≥1469 → 676; little → 421) |

`config-dreamlte.sh`: `ARM_EXYNOS_BUS_DEVFREQ` (pulls in
`DEVFREQ_EVENT_EXYNOS_PPMU`), and **`pd_ignore_unused` is gone from
CMDLINE** (`clk_ignore_unused` stays). Config diff against the previous
build: exactly these three lines.

Image for phone 2: `out/new-boot-phone2-power.img` (md5
1ee1f7ddf994e9e15743a0752f057991, template `repack/phone2-backup/sda7-BOOT.img`).
Fallback: `out/new-boot-phone2-prime.img` (md5 2b2b0106…).

Known limits: MIF never goes above 676 MHz unless asked (only the CPUs vote;
the vendor Mali driver also asked for MIF per GPU level, e.g. 546 MHz →
1794). Raise the floor by hand with
`echo 1794000000 > /sys/class/devfreq/bus-mif/min_freq` if the GPU or a 4K
DP mode suffers. The display has no bandwidth vote yet.

Test plan (each step ≤60 s):
1. Boots, ssh over Wi-Fi, kiosk on the TV.
2. `dmesg | grep -iE "exynos-bus|acpm|constraint|genpd|power-domain"`: the
   bus registers "(421000 KHz ~ 1794000 KHz)", no "constraint table not
   accepted".
3. Domains: `acpm-tool.py`-style read of STATUS for the 9 domains = 0
   (`/sys/kernel/debug/pm_genpd/pm_genpd_summary` lists them "off").
4. MIF: `cat /sys/class/devfreq/bus-mif/{cur_freq,trans_stat}`; with the
   cores idle it should sit at 421 MHz; `acpm-tool.py regs` shows PLL_MIF off.
5. Display: TV and panel without glitches; `glmark2-es2-drm` or vkmark
   score against kernel #56 (GPU with MIF ≤676 MHz).
6. `meas.sh` (§0.10 method) against the −1335…−1616 mA baseline.

Added after the first boot: **0052** (exynos-bus `samsung,devfreq-voters` +
`samsung,voter-levels`: other devfreq devices set a PM QoS minimum on the
bus) and **0053** (the GPU votes MIF 421/1014/1352/1540/1794 MHz at
260/338/385/455/546 MHz, vendor `gpu_dvfs_table`).

**Results on phone 2:**

| Kernel / image | Result |
|---|---|
| #57 `new-boot-phone2-power.img` (0048-0051) | boots; 9 domains off (`pm_genpd_summary`); bus-mif 421-676 MHz, PLL_MIF off; DP 1080p fine. **vkmark 492** against 797 with MIF pinned at 1794: the GPU starved |
| #58 `…-power2.img` (+0052 first version, + 0053) | **GPU hung**: `gpu sched timeout` at 28 s, vkmark stuck, devfreq sysfs hung. sysrq-w: `devfreq_cooling_set_cur_state` → `dev_pm_qos_update_request` (holds `dev_pm_qos_mtx`) → GPU devfreq set_target → our POSTCHANGE notifier → `dev_pm_qos_update_request` again: self-deadlock |
| **#59 `new-boot-phone2-power3.img`** (md5 6d51917d…, 0052 applies the vote from a work item) | boots; vkmark **1040**, MIF follows the GPU (546 → 1794, 455 → 1540) and drops to 421-676 when idle; 0 GPU timeouts; 9 domains off; DP fine (one DECON2 underrun at boot, also on #56) |

Power with the kiosk (§0.10 method): −1354 mA at 3.81 V and −1445 mA at
3.77 V ≈ 5.2-5.45 W, against 5.6-5.9 W on #56; sensors 79-92 °C against
84-95 °C. About 0.3-0.5 W less, the same order as Firefox's noise.

Boot noise, harmless: "exynos-bus bus-mif: failed to add devfreq dev with
passive governor" (deferral until cpufreq is up) and one "cpu cpu0: Failed
to set required opps: -16" (cpufreq sets an OPP before the MIF OPP table
exists; the OPP core links it lazily, later calls succeed).

Still open: a long stability run of #59 (MIF switching ~10 times a second
with the kiosk; the vendor waits 20 ms between MIF changes), the display
bandwidth vote (4K30 DP not tested with MIF below 1794), 208/286 MHz,
VTS/abox/IVA in DT (P1b), a quiet-system measurement.

#### Tests on #59 (2026-12-09 evening, phone 2, battery 50 %, panel off, TV on)

**4K30 with MIF scaling** (`swaymsg output DP-1 mode 3840x2160@30Hz`, link
HBR2 x2, counter in `/sys/kernel/debug/dri/1/DP-1/exynos_dp_link`):

| Run | MIF | Underruns |
|---|---|---|
| 1080p60 kiosk, first 6 min after boot | scaling | 3 (1 at boot) |
| 4K30 kiosk, 45 s | scaling, read 676 MHz at every sample, 98 switches | 1 (at 39 s) |
| 4K30 kiosk, 42 s | `min_freq` 1794 MHz, 0 switches | 0 |

676 MHz is enough bandwidth for 4K30 (no steady underruns). The rare single
underruns appear only while MIF switches, at 1080p too: the likely cause is
the DRAM switch itself, not bandwidth. Patch (b) (fewer switches) comes
before a bandwidth vote; the vote is not needed for now.

**Quiet phone** (`/tmp/meas.sh`, §0.10 method, 12 × 2 s after 6 s settle;
"paused" = every Firefox process SIGSTOPped, sway still drives the TV at
1080p60):

| State | Battery | ≈ Power | Max zone |
|---|---|---|---|
| kiosk running | −1448 mA at 3.82 V | 5.5 W | 94 °C |
| Firefox paused | −866 mA at 3.85 V | **3.3 W** | 80 °C |
| paused + MIF pinned 1794 | −955 mA | 3.7 W | 80 °C |
| paused + core idle off (state1 disabled) | −907 mA | 3.5 W | 78 °C |

- Firefox costs ~2.2 W; MIF scaling saves ~0.35 W quiet (same as under
  load); per-core idle only ~0.15 W.
- With Firefox paused the CPUs are ~1 % busy, yet **policy1 (big) sits at
  1703 MHz** and **MIF switched ~25 times a second** (206 in 8 s): the
  sugov:0/sugov:1 threads keep changing the CPU OPPs and each change drags
  MIF along through `required-opps`. More reason for (b).
- ~3.3 W quiet is mostly static (big cluster never powers down, DP/DECON2,
  Wi-Fi, rails). Big-cluster power down (P4) and a lower idle big OPP are
  the candidates; the per-core numbers say core idle alone is small.

#### Patches 0054-0057 (2026-12-09, built, not flashed)

| Patch | What |
|---|---|
| 0054 | exynos-pm-domains: `samsung,exynos8895-pd-{abox,iva,vts}`, a vendor step before power-off on a second reg range (abox: PMU 0x2528 bit 16 = 1; iva: 0x136d0028 then 0x136d0000 bit 0 = 0; vts: 0x14001000 bit 0 = 0, wait bit 16), plus the binding |
| 0055 | DT: pd_abox, pd_iva, pd_vts |
| 0056 | exynos-bus: `samsung,min-switch-interval-ms` and `samsung,down-hold-ms`; a change that comes too early keeps the rate and a delayed work item runs `update_devfreq()` when it is allowed |
| 0057 | DT: bus-mif 20 ms interval, 100 ms down-hold |

Image: `out/new-boot-phone2-power4.img` (md5 262cf569d3a4f6a91b185c22c6d92420),
also at `/root/` on phone 2. Fallback: `new-boot-phone2-power3.img` (#59).

Test plan (each ≤60 s):
1. Boots, kiosk on the TV; `dmesg | grep -iE "power domain|pre-off|exynos-bus"`: no "pre-off step failed" or "disable failed".
2. `pm_genpd_summary`: 12 domains off (ABOX, IVA, VTS added).
3. MIF: transitions per second from `trans_stat`, kiosk and Firefox paused (before: ~3.5/s and ~25/s).
4. vkmark against #59 (1040): GPU votes still raise MIF at once (increases wait at most 20 ms).
5. 4K30 underrun run as above (45 s) and `meas.sh` kiosk / paused.

**Results on phone 2, kernel #60 (2026-12-09):**

| Check | #59 | #60 |
|---|---|---|
| Boot, dmesg | ok | ok, no pre-off or power-off errors |
| Domains off (`pm_genpd_summary`) | 9 | **12**; STATUS of ABOX/IVA/VTS (0x16484004/144/1a4) = 0x001C0000 |
| MIF switches, kiosk | ~3.5/s | **0.25/s** (5 in 20 s) |
| MIF switches, Firefox paused | ~25/s | **2.65/s** (53 in 20 s) |
| Underruns, first ~6 min at 1080p | 3 (1 at boot) | **0** |
| 4K30, 45 s, kiosk | 1, 98 switches | 1 in the first 5 s after the mode set, then 0; 3 switches |
| Power, kiosk | 5.5 W | 5.4 W |
| Power, Firefox paused | 3.3 W | 3.25 W |

vkmark (7 scenes × 4 s in the sway session, `PANVK_DEBUG=sync`): 660 with
the kiosk running, 417 with Firefox paused (GPU stays at 260 MHz → MIF
421), 758 paused with MIF pinned at 1794. The 1040 of #59 was taken under
unrecorded conditions, so these don't compare. With the sync debug flag
vkmark waits on the CPU every frame: the GPU stays at its lowest OPP, its
vote stays at 421 MHz, and the score follows MIF. That comes from the vote
tables (0053), not the rate limit: GPU votes raised MIF at once in the
run (338 → 1014). Open: an A/B on the same command against #59, or a MIF
floor while a Vulkan/GL client runs.

**Kiosk renderer × TV mode (#60, 2026-12-09, `meas2.sh`, 24 s each, temps
not settled):**

| Firefox renderer | TV | Power | CPU busy (of 8) | Firefox CPU | GPU avg | MIF avg | Hottest big |
|---|---|---|---|---|---|---|---|
| software (kiosk default) | 1080p60 | 5.41 W | 30 % | 220 % | 260 | 676 | 94 °C |
| software | 4K30 | 5.52 W | 23 % | 180 % | 266 | 704 | 98 °C |
| GPU (`gfx.webrender.all`) | 4K30 | 5.69 W | 22 % | 155 % | 353 | 1183 | 88 °C |
| GPU | 1080p60 | 5.02 W | 28 % | 182 % | 306 | 1045 | 90 °C |

- `gfx.webrender.software = false` alone, or no pref, still renders in
  software (0 ms GPU time in fdinfo, with `profiling` = 1): Firefox ESR
  blocklists this GPU. Only `gfx.webrender.all = true` puts WebRender on
  Panfrost. The CPU/GPU comparison of 5af6eae was probably software vs
  software.
- All four within ~0.7 W, the noise is ~0.4 W. Firefox needs 1.5-2.2
  cores in every case: the heat is the page's own work (script, layout,
  the cross-fading panel), not the renderer or the resolution.
- **Correction:** after each `pkill` Firefox reopened on the internal
  panel (workspace 2, DSI-1, powered off), not the TV, so the two GPU rows
  above (and maybe the 4K CPU row) are not valid. Also `prefs.js` keeps
  `gfx.webrender.software = true` once set: GPU rendering needs `all` true
  and `software` false in user.js. Back-to-back with Firefox checked on
  DP-1 at 1080p: **GPU 6.0 W** (GPU 326 MHz, MIF 1098 MHz, 1.9 cores) vs
  **software 5.1 W** (MIF 676, 1.9 cores). GPU rendering costs ~0.9 W and
  still draws some shadows/glows as solid boxes.
- **Where the kiosk CPU goes (#62, 2026-12-09):** Firefox hidden (window
  on another workspace) drops from ~240 % to 12 %: the page's scripts are
  cheap, the cost is drawing. The WebRender profiler HUD
  (`gfx.webrender.debug.profiler`) showed ~12 fps continuously, ~150 ms
  CPU per frame (Renderer ~50-60 ms, scene/display list ~25 ms), only ~4
  picture tiles re-rasterized per frame: the page never stops changing, so
  Firefox draws as fast as the CPU allows and the 30 fps cap never applies.
  720p instead of 1080p and 1080p30 changed little. (Tests of reduced
  motion, CSS animations off, blur/shadows off, frame_rate 10/2, Wayland
  vsync off and the native compositor were contaminated: **prefs removed
  from user.js stay in prefs.js**; reset them with explicit defaults.)
- **Firefox on the little cores** (`taskset -a -p 0xe1` = cpu0,5-7, all
  Firefox processes), clean A/B, 30 s each: **5.40 W → 4.22 W**, big
  probes 87-94 → 78-82 °C. Firefox gets fewer frames per second, which a
  dashboard does not need.
- Bigger levers: fewer frames (`layout.frame_rate`), reduced motion if
  the page honours it, a big-core frequency cap for the kiosk (pinned
  cpufreq saved ~0.7 W earlier), or changing the page.

**Firefox GPU vs CPU, fair A/B, and the switch to Chromium (#62,
2026-12-09, phone 2, 1080p on DP-1, browser on the little cores, test
Firefox from a copy of the kiosk profile with every pref explicit):**

- Frames, WebRender profiler HUD, 30 fps cap, Wayland vsync on (the old
  kiosk setup): **software 11 fps, GPU 26 fps**. Same CPU either way
  because the page keeps Firefox drawing as fast as it can: GPU mode made
  2.4× the frames, so "GPU saves no CPU" was a measurement artifact.
- **`layout.frame_rate` does nothing on Wayland by default**: with 8 it
  still drew 17 fps (frames come from sway's frame callbacks). With
  `widget.wayland.vsync.enabled = false` it caps exactly (8 fps).
- At a real 8 fps (vsync off), `meas2.sh`, back to back:

  | Firefox at 8 fps | Power | Firefox CPU | GPU | MIF |
  |---|---|---|---|---|
  | software | 4.00 W | 192 % | idle | 676 |
  | GPU | 4.43 W | 155 % | 340 | 1197 |
  | GPU, MIF `max_freq` 676 MHz | 4.09 W | 157 % | 374 | 676 |

  GPU rendering costs ~20 % less CPU per frame; most of its extra power is
  the GPU → MIF vote of 0053 (MIF ~1.2 GHz for a GPU at 340 MHz). A lighter
  vote for the low GPU OPPs is still worth doing for any GPU client.
- Firefox GPU drawing errors (rounded corners square with broken corner
  marks, glows as hard-edged rectangles) are identical with
  `PAN_MESA_DEBUG=noafbc`, `nocrc`, `nofp16`, `linear` and with
  `gfx.webrender.use-optimized-shaders = false`: not AFBC, CRC, fp16 or
  tiling. Probably a Panfrost v6 shader/compiler issue hit by WebRender's
  clip and blur shaders (not isolated). Mesa main is cloned on phone 2
  (`/root/mesa-main`, deps installed), not built yet.
- **Chromium 156** (trixie, `--ignore-gpu-blocklist
  --enable-gpu-rasterization --enable-zero-copy`) draws the page right on
  Panfrost: GPU at 260 MHz, MIF ~633-676. 3.58 W (HUD ~12 fps while the
  page settles, 230 % CPU) and 3.71 W as the kiosk after a reboot (246 %),
  phone cooler than in the Firefox runs (big ~67 °C vs ~75 °C), so not a
  clean A/B against Firefox's 4.0 W. The kiosk now runs Chromium
  (`s8-kiosk`, README "Kiosk (Chromium)").
- Chromium pitfalls found: it segfaults in libxkbcommon
  (`xkb_state_update_mask`, gdb) on the seat keymap that wvkbd / wtype
  leave; `swaymsg input type:keyboard xkb_layout us` before the start fixes
  it, so typing the login with wtype is out: `s8-kiosk-login` fills the form
  through DevTools (127.0.0.1:9222). With `PAN_I_WANT_A_BROKEN_VULKAN_DRIVER`
  in the environment it tries Vulkan and fails (unset in `s8-kiosk`). It
  segfaults on SIGTERM (harmless). In `swaymsg exec`, commas split commands.
- **Chromium kiosk, cores × refresh (#63, 2026-12-09).** "Page fps" =
  `requestAnimationFrame` rate over 10 s through DevTools (`/root/fps.sh`);
  Chromium's own FPS counter shows compositor frames (~30 at 60 Hz even on
  the little cores) and hides that the page's main thread is saturated.
  Back to back at 30 Hz, `meas3.sh` (meas2 with `PAT=chromium`):

  | Setup | Power | Page fps | Chromium CPU | GPU / MIF | Big cores |
  |---|---|---|---|---|---|
  | little 0,5-7, 30 Hz | 3.94 / 3.99 W | 2.8 / 2.1 | 231 % | 260 / 633 | 71-75 °C |
  | all, 30 Hz (two runs) | 4.35 / 4.77 W | 27.8 / 27.9 | 194-195 % | 283 / 747-776 | 78-80 / 85-87 °C |
  | all, 30 Hz, first minutes after boot (Grafana loading) | 4.6-5.3 W | 27 | | 307-379 / 1141-1241 | 79-85 °C, big max 2.0 GHz once (thermal) |
  | all, 60 Hz | 5.71 W | 48-50 | 230 % | 538 / 1772 | 82-85 °C, rising |
  | little, 60 Hz (two runs) | 3.58-3.81 W | 2-5 | 209-283 % | 260 / 590-633 | 67-76 °C |

  30 Hz vs 60 Hz on the little cores made no consistent difference (the
  main thread is the limit). Profile of the page process (CDP Profiler,
  `/root/cdpprof.py`): `(program)` (Blink native: style, layout, paint)
  38 %, grafana.example scripts 34 %, dashboard.example 23 %. The
  renderer main thread sat at ~92 % of one A53. Two single readings of
  3.3-3.5 W for all cores at 30 Hz right after the 60 Hz run were not
  reproduced (charger cut in during at least one); ignore them.
  Default now: all cores, TV at 1080p30 (`kiosk.conf`), as the user
  found Grafana too slow on the little cores.
- Two hard freezes of phone 2 during these tests (during `apt install`
  with Firefox running; while restarting Firefox after Chromium). Nothing
  in the journal or kernel log, temperatures 68-75 °C, 2.6 GB free: looks
  like the idle hang of §0.9 (idle on via cmdline), not heat or memory.

### 0.11 Kernel power goals (2026-12-12): lower the idle floor

Why the same phone runs cool on Android: the vendor kernel switches off
what nobody uses (cluster power down, system idle, GPU domain, bus DVFS),
the hardware composer keeps the GPU out of composition, and the scheduler
keeps light work on the little cores at low clocks. Here the phone draws
**~3.25 W with the browser paused and the CPUs ~1 % busy** (§0.10, #60);
Android docked at rest is well under 1 W. The kiosk adds only 0.7-1.5 W on
top, so the floor is the target. Leakage grows with temperature (TMU
60-69 °C at boot), so a lower floor also lowers the cost of every load.

Out of scope here (user, 2026-12-12): CPU/GPU frequency caps and kiosk page
optimisation. Every phone test ≤60 s.

| # | Goal | Notes | Status |
|---|---|---|---|
| K1 | **Big cores at 1703 MHz while ~1 % busy** (not reproduced, below) | §0.10: with the browser paused policy4 sat at 1703 MHz and MIF switched ~25/s. Check schedutil `rate_limit_us`, the energy model in debugfs (`/sys/kernel/debug/energy_model`), EAS on (`/proc/sys/kernel/sched_energy_aware`, needs SCHED_MC + EM + schedutil + asymmetric capacity), iowait boost, what runs on the big cores (`/proc/stat`, `perf`/`trace` sched_switch), uclamp | open |
| K2 | **Idle stability** | §0.9 long run is still open, and two hard freezes of phone 2 in §0.10 look like the idle hang. Short soaks (≤60 s each) with every CPU idling, then under light load; pstore/ramoops to catch the freeze | short runs pass on the panel; docked (DP) not covered |
| K3 | **Big-cluster power down (CPD)** | §2 "CPU idle states": `CLUSTERn_CPUSEQUENCER_OPTION` bit 0, PSCI 0x01000000 cluster state from the last big core (the M2 cluster leaks the most). After K2 | tried in kernels #64-#66, hangs the phone; patches dropped (2026-12-12), lead = missing PMU init (below) |
| K4 | **GPU off when idle** | HANDOFF-GPU G3c / P5: `pd_g3d` with the CMU_G3D pre/post writes, Panfrost runtime PM (autosuspend ~50 ms) | measured by hand: ~0.02 W, low priority |
| K5 | **Lighter GPU → MIF vote** | 0053 votes MIF ~1.2 GHz for a GPU at 340 MHz; most of GPU-mode power in §0.10 was that vote. Retune the low GPU OPPs against vkmark (4 s scenes) | no clear gain on the panel (below) |
| K6 | **Thermal: IPA** | `THERMAL_GOV_POWER_ALLOCATOR` is off; step_wise jumps between trips. The DT already has `dynamic-power-coefficient`; needs `sustainable-power` and a GPU power model | open |
| K7 | **System idle (SICD) / s2idle** | the vendor's whole-SoC low-power state when every core idles; needs the PMU sequences of §2/§7. Last, after K2/K3 | open |
| K8 | **INT / DISP bus DVFS, clock gating** | INT follows MIF in the APM today; DISP not scaled; P3 clock gating (low gain measured) | open |
| K9 | **Direct scanout of a fullscreen client** | check that sway scans out Chromium's buffer on DP-1 without a GPU composition pass (after 0047 PRIME import); the vendor uses DECON planes as a hardware composer | not happening: Chromium's buffers are larger than the output (cropped); needs DECON source crop (below) |

| K10 | **What the DP output costs** | quiet docked (TV, 1080p) was 3.25 W on phone 2 vs 1.15 W on the panel on phone 1 (below): DECON2 + DP PHY/link + their MIF votes, or heat-driven leakage at ~80 °C. Measure TV on/off back to back when a TV is available; all freezes so far were docked | open (no TV now) |

Order: K1 (cheap, maybe tenths of a watt) → K2 → K3 → K4 → K5 → K6 → rest.

#### Results, phone 1, panel only (2026-12-12)

Phone 1 (kernel #55 → **#63**, all patches to 0060; rootfs brought up to
date in place: chromium, wtype, curl, pciutils and every project file of
`build-rootfs.sh`). No TV: tests on the internal panel. Load: the kiosk Chromium fullscreen
on a local test page (not kept in the repo) with four canvas line charts
redrawn every frame, a small table updated twice a second, one CSS
animation and a blurred glow; its frame rate was read from the tab title
through DevTools (`curl -s 127.0.0.1:9222/json`). "dash" below = that page.
`/root/meas.sh <label>`: the §0.10 method in 30 s (charger held off, 12 × 2 s).

| State (#63, panel on, brightness 12) | Power | CPU busy | MIF / GPU avg | Max zone |
|---|---|---|---|---|
| Chromium stopped (SIGSTOP) | **1.15 W** | 0.3 % | 484 / 260 MHz | 36 °C |
| test page `dash` (60 fps, longest frame gap 17 ms) | 2.12 W | 25 % | 1479 / 409 MHz | 43 °C |

- **K1 not reproduced**: with Chromium stopped, 20 s of `time_in_state`:
  big (policy1, CPUs 1-4) 19.9 s at 741 MHz, little 19.1 s at 455 MHz,
  every CPU < 1 % busy; EAS on (`sched_energy_aware` 1, EM for both
  clusters). The 1703 MHz of §0.10 was a `scaling_cur_freq` sample, which
  keeps the last rate set before the core went idle. Use `time_in_state`.
- MIF sits at 676 MHz rather than its 421 floor at times while quiet: to
  look at with K5.
- **K2 short runs pass**: `/root/idlestress.py N` (one process per CPU,
  random 0.5-4 ms sleeps): 45 s quiet ≈ 92,000 core power downs, 40 s with
  the test page ≈ 48,000 (page still 60 fps): no hang, no kernel message.
  This does not cover the docked case (DP), where all freezes happened.
- Recurring Panfrost `js fault ... DATA_INVALID_FAULT` (and once a sched
  timeout) when Chromium starts and now and then while it draws; the page
  keeps running. Also two gpiolib WARNs (`gpiochip_get_direction`) at
  boot. Both noted, not chased yet.

#### K3: big-cluster power down, tried in kernels #64-#66 (patches dropped)

The two patches of this attempt (0061, 0062) were deleted on 2026-12-12
because enabling them hangs the phone; the kernel is built without them
again. What they did, for the next attempt:

PSCI part: `psci_set_suspend_override()` in drivers/firmware/psci/psci.c (a CPU PM notifier picks the
power_state of this CPU's next suspend; only for states that lose context,
so `cpu_suspend`/`cpu_resume` stay). exynos8895-cpupm part: the vendor
CPD: the last big core (all online big cores in core power down, tick
stopped, expected sleep ≥ `cpd_residency_us` 3000) runs cluster0_off
(SYS_PWR, QCH, CLKSTOP_OPEN, CLKSTOP, CPUSEQUENCER_OPTION bit 0) and
suspends with 0x01000000; the first big core to wake runs cluster0_on
(QCH and CLKSTOP CONFIGURATION, wait STATUS, clear the sequencer bit). A
cpufreq transition notifier blocks CPD and wakes the cluster (IPI, wait)
during big cluster frequency changes. Off by default:
`/sys/module/exynos8895_cpupm/parameters/cpd`, counters `cpd_entries`,
`cpd_exits`, `cpd_wake_timeouts`.

Boot log #64: the bootloader leaves the cluster0 "off" values in place
(SYS_PWR 0xfffffff0, QCH 0xffffffff, CLKSTOP_OPEN 3, CLKSTOP 1), QCH and
CLKSTOP CONFIGURATION/STATUS 1/1, sequencer status 1.

**First test (quiet, cpd=1 for 20 s): ❌ hang.** Counters rose ~13,000/s
(238,191 entries = exits in 20 s, 0 wake timeouts, sequencer status 1 at
every sample, big cluster at 1469 MHz instead of 741): each cluster
suspend ends at once. A minute after cpd was set back to 0 the phone
answered ping but no ssh (processes stuck): forced restart needed.
Reading: the firmware either refuses 0x01000000 at once or does part of
a cluster power down and returns; a core left non-coherent would fit the
later hang. Next: count PSCI return codes and time per cluster suspend,
read CLUSTER0_CPUSEQUENCER_STATUS before the "on" sequence, read pstore.

**Kernel #65/#66** add bring-up counters (`cpd_short` < 100 µs, `cpd_long`
≥ 1 ms, `cpd_seq_off`) and `cpd_mode` (0 full, 1 PMU sequences only with
the core PSCI state, 2 PSCI cluster state only). Test logger
`/root/cpdtest.sh MODE SECONDS` (counters to `/root/cpdlog`, fsync at 10 Hz).

- #65, mode 0, 3 s: hung inside the window (no counters).
- #66, **mode 2** (PSCI 0x01000000, no PMU writes), 10 s: ran; 19,913
  cluster suspends, 19,912 shorter than 100 µs, PSCI almost never
  refused (cpuidle `rejected` +1..+6 per big core), entries stopped
  growing partway. **The phone hung ~30 s after the run, with cpd back
  at 0.** So the firmware's handling of the cluster state alone breaks
  the system later, when the cluster does not really power off: it
  probably tears down cluster state (L2/coherency) and only rebuilds it
  on a real cluster power-up.
- ramoops keeps nothing here, not even across a warm reboot (a
  /dev/kmsg marker was gone): pstore is no help for these hangs.
- Three forced restarts in total. K3 set aside (2026-12-12).

**Why the cluster probably never powers off: the vendor's one-time PMU
init is mostly missing.** Read-only check of the 101 PMU entries of
`pmucal_lpm_init` (pmucal_system_exynos8895.h; script
`/root/lpmcheck.sh` + `/root/lpm_pmu.txt`) on #66: **61 differ** from the
vendor values. Not set by S-Boot:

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

(The other 42 table entries are outside the PMU, in blocks that may be
powered off: not read.) Next for K3 (and K7): apply the whole PMU part of
`pmucal_lpm_init` at boot, the way 0035 applies its CPU part, check that
nothing else changes (one boot, the idle soak, the power numbers), then
try CPD again in mode 0 for a few seconds.

#### K4, K5, K9 on phone 1, panel (kernel #66, 2026-12-12)

**K4, GPU domain off: worth ~0.02 W, low priority.** With the desktop
stopped Panfrost is runtime-suspended (it already powers its shader cores
and L2 down: 50 ms autosuspend, mainline). Switching pd_g3d off by hand
with the vendor g3d_off steps (EMBEDDED_G3D_CONFIGURATION 0x164840e0 = 0,
STATUS → 0x001C0000 at once; CMU_G3D +0x100 bit 4 = 0, +0x140 bit 4 = 0:
PLL lock bit 29 clears) and back on (restoring the values read before:
+0x140 0xA0A00412, +0x100 0x10; +0x148 already reads the vendor "off"
value 0x10000001 while on): 1.10 W → 1.08 W, within noise. The GPU
rendered normally afterwards. Vendor notes for a driver later: the Mali
driver refuses DVFS while the domain is off and sets no rate at power on;
Panfrost suspends its devfreq on runtime suspend, so the same holds; the
0053 MIF vote would have to drop while the GPU is off.

**K5, GPU → MIF vote: no clear gain on the panel.** The `dash` page keeps
the GPU at 546 MHz at 1440×2960/60 fps (67 of 70 s, also from a clean
boot), so 0053 holds MIF at 1794:

| dash page, MIF | Power | Page fps / longest gap | CPU busy |
|---|---|---|---|
| free (1794) | 2.50-2.52 W | 60 / 33-67 ms | 24 % |
| max 1014 | 2.37 W, then 2.55 W (repeat) | 60 / 17 ms | 27-28 % |
| max 676 | 2.70 W | 60 / 33 ms | 33 % |

At 676 the memory starves the page and power rises. 1014 is enough for
this page but saves nothing measurable. The ~0.4 W of §0.10 was with
Firefox on the TV. A bandwidth-driven MIF governor (PPMU) is the proper
fix if this comes back; not worth a table change now.

**K9, direct scanout: not happening; sway composites every frame.**
Panfrost fdinfo (`profiling` = 1): in 10 s sway used 3.2-3.8 s of GPU
time, Chromium 15-21 s (engines summed). Why:

1. At scale 3 the panel is 480×986.67 logical, so a fullscreen window
   is 1440×2958 pixels: wlroots logs "Primary buffer size mismatch".
   Scale 4 (360×740, Android's logical size on this phone) removes that
   message but sway's GPU time stays the same.
2. The software cursor ("Falling back to software cursor on output
   DSI-1"): hiding it (`seat seat0 hide_cursor 100`) changed nothing.
3. **Chromium's buffers are never the output size**: WAYLAND_DEBUG of a
   fullscreen Chromium shows ARGB8888 (AR24) dmabufs of 2000×2960,
   2080×3328, 2560×3040 … (no subsurfaces, opaque region set), cropped
   by a viewport. The DECON driver (0040) scans out whole buffers only,
   and the display debugfs shows only sway's three 1440×2960 XR24
   swapchain buffers ever added: wlroots never tries a Chromium buffer.
   The display driver also exposes an unused second plane (plane-1).

Options, each its own project: source-crop (and stride) support for the
DECON plane so cropped client buffers can be scanned out; or a Chromium
setting that allocates exactly sized buffers. Panel scale 4 would also
be needed (or a fullscreen window whose size divides evenly).
Measure every step with the §0.10 method (battery `current_now`, charger
held at 100 mA) in the "quiet" state: sway on the TV, browser stopped.


## 1. Where we are today

(Original study table. Since then: CPU frequency, thermal, EAS and core idle
are done, §0.8-0.9; power management is the open part, §0.10.)

| Item | State in our kernel | Notes |
|---|---|---|
| 8 CPUs online | ✅ | PSCI `cpu_on` (EL3 in S-Boot), `enable-method = "psci"` |
| CPU topology | ✅ | `cpu-map`: cluster0 = 4× A53 (MPIDR 0x100-0x103, cpu0-3), cluster1 = 4× Mongoose M2 (MPIDR 0x0-0x3, cpu4-7). Boot CPU is an **A53** |
| PMU (perf) | ✅ in DT | `arm,cortex-a53-pmu` (SPI 24-27), `samsung,mongoose-pmu` (SPI 40-43); mainline `arm_pmuv3` knows both |
| Timer | ✅ | arch timer 26 MHz + MCT (`samsung,exynos8895-mct`) |
| CPU frequency scaling | ❌ | `config-dreamlte.sh` does `-d CPU_FREQ`. CPUs stay at whatever S-Boot left (unknown, see §8) |
| CPU idle (beyond WFI) | ❌ | `-d CPU_IDLE`, no `idle-states` in DT. Only WFI |
| CPU hotplug | ⚠️ off only | `online=0` works, but `online=1` fails (`CPUn: failed to come online`, `failed in unknown state : 0x0`) for both clusters. The core stays offline until a reboot. See §0.6 |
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
| IPC channels used by Linux | 0 clock/**CPU+all DVFS requests** (cal-if uses the `clock` node's channel), 1 devfreq, 2 S2MPS17 over SPEEDY, 4 acpm core (plugin attach/detach), 5 MIF notification APM→AP | see §0.2 |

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
| per-channel struct | `id, reserved[3], rx_rear, rx_front, rx_base, reserved1[3], tx_rear, tx_front, tx_base, qlen, mlen, reserved2[2], poll_completion` | `id, field, owner, type, {rx_rear, rx_front, rx_base, rx_indr_buf, rx_indr_buf_base, rx_indr_buf_size, tx_rear, tx_front, tx_base, q_len, q_elem_size, credit, mbox_addr}, ap_poll` | **same layout** (72 bytes = 18 words, verified on the phone; rx_rear @0x10, tx_rear @0x28, qlen/mlen @0x34/0x38, poll flag @0x44); gs101's "reserved" words are the 8895's field/owner/type, indirection buffer and credit/mbox_addr. The AP uses the APM's `rx_*` as its TX queue and `tx_*` as its RX queue, exactly like mainline (`acpm_chans_shmem_init`) |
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
