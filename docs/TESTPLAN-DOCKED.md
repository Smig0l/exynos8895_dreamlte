# Test plan: docked heat and power (patches 0061-0065)

Everything here was written and compile-tested without the phone. Do the
tests in this order: each step only changes one thing, and the risky ones
come last. Every test says how to undo it without rebuilding.

Write the results into the "Result" lines (or paste the outputs into the
chat) so the defaults can be fixed afterwards.

## 0. Before you start

- Build with the whole series (`scripts/build-all.sh`, `scripts/repack.sh`)
  and rebuild the rootfs files or copy them by hand:
  `s8-dock-diag` → `/usr/local/bin/`, `90-s8-thermal.rules` →
  `/etc/udev/rules.d/`.
- Keep the previous `boot.img` next to the new one (README §7) so you can
  flash back from download mode.
- Forced restart if the phone hangs: Vol Down + Power for about 10 s.
- Every hang so far left nothing in the logs. For tests 5-6 keep a second
  terminal on the phone with `dmesg -w` over ssh (USB network) so the last
  lines are on the PC.
- Dock as usual: TV on the hub, charger on the hub, kiosk running.

Checks right after boot (paste the output):

```sh
uname -a
dmesg | grep -E 'exynos8895-cpupm|max77865|power_allocator|DisplayPort|panel' | head -80
for z in /sys/class/thermal/thermal_zone*; do echo "$(cat $z/type) $(cat $z/policy) $(cat $z/temp)"; done
cat /sys/module/exynos8895_decon/parameters/panel_off_stop      # 1
cat /sys/module/exynos8895_cpupm/parameters/cpd                  # N
```

Expected: `big0-thermal power_allocator`, every other zone `step_wise`;
`max77865-charger ... charger temperature from charger-thermal`;
`exynos8895-cpupm: N of 68 vendor lpm_init PMU values differed (write 1
...)`, with one line per differing register before it.

Result (2026-12-14, phone 2 docked, TV 1080p30, kernel #69): as expected.
big0 `power_allocator` (sustainable_power 500, k_po 39, k_pu 78, k_i 7),
all other zones step_wise; `panel_off_stop` Y, `cpd` N; charger
temperature from charger-thermal; `57 of 68 vendor lpm_init PMU values
differed`. No new warnings (gpiolib and the brcmfmac `__flush_work` ones
are in #62 too).

## 1. Baseline: s8-dock-diag (no new feature changed by hand)

```sh
s8-dock-diag                      # ~5 min, charging held off, restored at the end
```

It runs: kiosk, quiet (Chromium stopped), panel-frames / panel-stop
(patch 0061 off / on), dp-off (TV output off). Paste the whole output
(also in `/root/dock-diag-*.txt`).

What to look for:

- `panel-frames` − `panel-stop`: what 0061 saves. Expected 0.1-0.3 W.
- `quiet` − `dp-off`: what the TV output itself costs.
- `quiet` against the 1.15 W panel floor: the static docked cost.
- `irq/s`: nothing in the thousands; DECON lines at the refresh rate
  (30 or 60, up to 2× that).

Result (short runs, SETTLE 10 MEAS 20, phone tests stay <= 60 s):
panel-frames 3.21 W, panel-stop 2.93 W (**0061 saves ~0.28 W**). kiosk
4.48 W, quiet 3.04 W, against #62 on the same phone just before: kiosk
4.96 W, quiet 3.13 W. dp-off not run.

## 2. Patch 0061: panel frames stopped while docked

Already on by default; test 1 measured it. Also check it behaves:

1. With the TV connected and the panel off, touch the screen or press a
   volume key (s8-displayd wakes the backlight): the panel should show
   **black**, not an old frame, and nothing hangs.
2. Unplug the TV: the panel comes back with the desktop within a second
   or two (`s8-panel-auto`), and touch works.
3. Plug the TV back: the kiosk moves to the TV, the panel goes dark.
4. `systemctl restart s8-desktop` with the TV connected, then without.

If the panel stays black or frozen after 2: `echo 0 >
/sys/module/exynos8895_decon/parameters/panel_off_stop`, then turn the
panel output off and on (`swaymsg output DSI-1 power off; swaymsg output
DSI-1 power on`) and report it.

Result (remote part): DECON0 IRQs 0/s with DSI-1 off, ~60/s after
`swaymsg output DSI-1 power on`, 0/s again after off; `systemctl restart
s8-desktop` with the TV connected: kiosk back on DP-1 1080p30, panel off.
Not checked yet (needs hands): black panel on wake, TV unplug/replug.

## 3. Patch 0062 + udev rule: IPA on the big0 zone

Step_wise vs IPA, back to back, kiosk running, 10 minutes each. Let the
phone cool to below 60 °C between them, or run IPA first after a cold
start and step_wise the next day at the same time.

```sh
Z=$(for z in /sys/class/thermal/thermal_zone*; do [ "$(cat $z/type)" = big0-thermal ] && echo $z; done)
cat $Z/policy $Z/sustainable_power $Z/k_po $Z/k_pu $Z/k_i
# log every 2 s for 10 min: big0 temp, big/little clock, GPU clock
for i in $(seq 300); do
  echo "$(date +%T) $(cat $Z/temp) $(cat /sys/devices/system/cpu/cpu1/cpufreq/scaling_cur_freq) \
$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq) $(cat /sys/class/devfreq/*gpu*/cur_freq 2>/dev/null)"
  sleep 2
done | tee /root/ipa-$(cat $Z/policy).log
echo step_wise > $Z/policy        # then the same loop again
echo power_allocator > $Z/policy  # back
```

Expected with IPA: big0 settles around 83 °C instead of oscillating
around it, the big clock moves in smaller steps, the little cores and the
GPU also give a bit. The page in the kiosk stays fluid (check by eye).

Tuning, if needed (all live, no reboot):

- Throttles too early / page gets slow below 83 °C: raise
  `sustainable_power` (try 800, then 1200).
- Still overshoots well above 83 °C: lower it (300).
- Oscillates: halve `k_po` and `k_pu`.

Undo: `echo step_wise > $Z/policy` (or delete
`/etc/udev/rules.d/90-s8-thermal.rules`).

Report: the two logs (or min/max/mean temperature and clocks of each),
and the `sustainable_power` that worked.

Result (50 s, kiosk, big0 78-82 C, below the 83 C control point): IPA
trims the little cluster (down to 598 MHz at times) and the GPU (max 455
MHz), leaves big at 2314 MHz; no step_wise cooling state in use. The
10-minute A/B against step_wise is not done (tests kept <= 60 s).

A/B done 2026-12-14 (kernel #82, 30 min in 5-minute blocks, logger in
the background): sustainable_power 500 only trimmed the little cluster and
GPU at no thermal or power gain; 1200 adopted as the DT default (results
in HANDOFF-CPU.md §5.4).

## 4. Patch 0063: charge current capped while the charger is hot

```sh
dmesg | grep max77865
C=/sys/class/power_supply/max77865-charger
cat $C/constant_charge_current     # the bootloader's value
for z in /sys/class/thermal/thermal_zone*; do [ "$(cat $z/type)" = charger-thermal ] && cat $z/temp; done
```

1. Docked with the kiosk for 30 min, below 80 % so it charges: does the
   charger thermistor reach 46 °C? If it does, `dmesg` shows `charger at
   46 C: charge current capped at 500 mA` and `constant_charge_current`
   reads 500000; once at 44 °C, `back to ... mA` and the old value.
2. If it never gets that hot, fake the temperature (THERMAL_EMULATION):
   `echo 47000 > <charger zone>/emul_temp` (wait 5 s,
   check dmesg and `constant_charge_current`), then `echo 0 >
   <charger zone>/emul_temp`. **Never write emul_temp on a TMU zone above
   109000** (critical trip = power off).

Undo: `echo 2150000 > /sys/module/max77865_charger/parameters/hot_charge_ua`
(cap = no cap; read at the next transition).

Report: the charger temperature reached docked, and whether the cap
lowered the zone temperatures.

Result: docked the charger thermistor reads ~60 C, so the cap is on
from ~6 s after boot (`charger at 60 C: charge current capped at 500
mA`). emul_temp 40000 -> `back to 1000 mA` (S-Boot's value), emul_temp 0
-> capped again at 63 C. Docked charging is therefore always 500 mA.

## 5. Patch 0065 step 1: vendor PMU init (lpm_init)

Risk: unknown; the values are the vendor's, written once. Possible
effects: none, a hang at once, or a hang later in idle.

```sh
dmesg | grep 'exynos8895-cpupm: lpm'          # the differing registers (paste)
echo 1 > /sys/module/exynos8895_cpupm/parameters/lpm_init
dmesg | tail -80                               # each register old -> new (paste)
```

Then, without rebooting:

1. 10 min docked with the kiosk, then `STEPS="quiet" s8-dock-diag` (any
   change against test 1?).
2. 10 min quiet (Chromium stopped: `pkill -STOP chromium`, later
   `pkill -CONT chromium`).
3. Power key: screen off and on; `systemctl restart s8-desktop`.
4. Reboot (`reboot`) and power off docked (README "Power off while
   docked"): do both still work?

If all is well, make it permanent for the next build: add
`exynos8895_cpupm.lpm_init=1` to `CMDLINE` in `scripts/config-dreamlte.sh`
and test one more boot.

Undo: reboot (it is not applied at boot unless on the command line).

Result (kernel #73, i.e. with 0066-0075 on top, kiosk running):
`lpm_init` 1 applied 57 registers, no hang in 50 s; quiet 3.03 W (no
change by itself). Screen on/off by key, reboot, docked power-off not
checked with lpm_init applied.

## 6. Patch 0064/0065 step 2: big-cluster power down (CPD)

Only after test 5 passed, **with lpm_init applied** (same boot, or on the
command line). Expect a hang; keep `dmesg -w` over ssh on the PC. The
earlier attempt hung within seconds (full sequence) or ~30 s later (PSCI
cluster state alone), see HANDOFF-CPU.md §9.2.

```sh
M=/sys/module/exynos8895_cpupm/parameters
pkill -STOP chromium                   # quiet, so the big cluster idles
grep . $M/cpd_*                        # counters before
echo 1 > $M/cpd; sleep 5; echo 0 > $M/cpd
grep . $M/cpd_*                        # after 5 s
```

Read: `cpd_entries` ≈ `cpd_exits` (+1 at most), `cpd_wake_timeouts` 0.
Then check the phone answers for 2 more minutes (ssh, `uptime` every 10
s). If it does:

1. 30 s with `cpd` 1, then 2 min watching; then 5 min; then with the
   kiosk running (`pkill -CONT chromium`).
2. Each time: the counters, and whether the big cluster really powers
   off: `cpd_entries` should grow slowly (tens to hundreds per second at
   most, not 13,000/s as in §9.2), and power (test 1's method) should
   drop in `quiet`: `STEPS=quiet s8-dock-diag` with `cpd` 0 and then 1.
3. If it hangs: note how long after `cpd` 1 it hung, and the last
   `dmesg -w` lines. Try once more with a longer residency (`echo 20000
   > $M/cpd_residency_us`) to see whether the number of cluster
   suspends matters.

Undo: `echo 0 > $M/cpd` (or reboot; it is off at boot).

Result (same boot as test 5, lpm_init applied): **no hang.** 5 s with
Chromium stopped: 147 entries = 147 exits, 0 wake timeouts. Then ~2.5
min with `cpd` 1 (quiet, then kiosk): 12045 entries = exits, ~200/s
with the kiosk, 0 wake timeouts, 0 freq wakes. Quiet 2.90 W with cpd 1 vs
3.03 W with 0 (~0.13 W, in the noise of 25 s samples). Longer runs and
cpd at boot still to do.

20-minute run (2026-12-14, kernel #82, phone 2, kiosk on the TV, charger
held off, lpm_init applied at runtime): 5 min `cpd` 0, then 15 min `cpd`
1. **No hang**: 177142 entries = exits, ~195/s, 0 wake timeouts, 0 freq
wakes; the phone answered every 30 s. Power 4.52 W with `cpd` 0 against
4.44 / 4.54 / 4.50 W in the three `cpd` 1 blocks, big0 77 °C in all:
**no measurable gain with the kiosk** (the big cluster is woken ~200
times/s, 3 ms residency). Panfrost faults (DATA_INVALID / TRANSLATION /
TILE_RANGE, a few `gpu sched timeout`) ran at 17-31 per 5 min from
13:33, before `cpd` was on; one burst of 287 in 5 min with `cpd` 1
(14:18-14:23), 1/min after. Not attributed to CPD; see the Panfrost item.

## 7. Not tested here, still open

- K7 (system idle / s2idle): not worth it docked. SICD needs every
  block in the vendor's idle-IP list idle, DECON included, and the TV is
  always scanning out; s2idle only applies with the screen off and the
  kiosk stopped. Left for later.
- K4 (GPU domain off, ~0.02 W) and K8 (bus clock gating): low gain.
- Panel frames only on change with the panel on (vendor behaviour, see
  HANDOFF-DISPLAY.md): a panel-side saving, not docked.
