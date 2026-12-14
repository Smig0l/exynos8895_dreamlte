# Test plan: GPU power domain and s2idle (patches 0066-0071)

Everything here was written and compile-tested without the phone. Do the
tests in order: part A (GPU domain) first, part B (s2idle) after. Every
test says how to undo it without rebuilding.

Write the results into the "Result" lines (or paste the outputs into the
chat) so the defaults can be fixed afterwards.

## 0. Before you start

- Build with the whole series (`scripts/build-all.sh`, `scripts/repack.sh`).
  Copy `scripts/rootfs-files/s8-sleep-test` to `/usr/local/bin/` (or
  rebuild the rootfs).
- Keep the previous `boot.img` next to the new one (README §7).
- Forced restart if the phone hangs: Vol Down + Power for about 10 s.
- `mount -t debugfs none /sys/kernel/debug` once per boot (the script
  does it too).

Checks right after boot (paste the output):

```sh
uname -a
dmesg | grep -iE 'G3D|panfrost|power domain|pd_g3d|s2mm005|max77865' | head -40
grep -E 'G3D|gpu' /sys/kernel/debug/pm_genpd/pm_genpd_summary
cat /sys/power/mem_sleep /sys/power/state     # [s2idle] / freeze mem
cat /sys/module/exynos_pm_domains/parameters/g3d_off   # Y
```

Expected: no `Power domain G3D ... failed`, no `PLL_G3D not locked`; G3D
listed in `pm_genpd_summary` with `13900000.gpu` under it.

Result (2026-12-14, phone 2 docked, kernel #71-#73 = this series with
0073-0075 on top): boots, no G3D or PLL errors; G3D in pm_genpd_summary
with `13900000.gpu`; `[s2idle]`, `freeze mem`; `g3d_off` Y.

---

## Part A: GPU power domain (0066-0068)

pd_g3d now goes off when Panfrost runtime-suspends (50 ms after the last
GPU job) and back on with the vendor CMU_G3D steps. Before it goes off the
GPU drops to 260 MHz (`opp-suspend`), so its MIF vote falls to 421 MHz.

Escape hatches:

- live: `echo on > /sys/devices/platform/soc@0/13900000.gpu/power/control`
  (GPU stays runtime-active, so the domain stays on);
- boot: add `exynos_pm_domains.g3d_off=0` to the kernel command line
  (domain always on, like before). Use this if the phone hangs during
  boot or as soon as sway starts.

### A1. Does it go off and come back?

Desktop stopped (`systemctl stop s8-desktop`), from ssh:

```sh
s8-sleep-test gpu                    # G3D "off", GPU runtime_status suspended
glmark2-es2-drm -b build:duration=5 2>&1 | tail -3   # or any GL client
s8-sleep-test gpu                    # off again a moment later
dmesg | grep -iE 'G3D|panfrost|js fault|mmu' | tail -20
```

Expected: G3D `off` while idle, `on` during the run; glmark2 renders and
scores as before (compare with HANDOFF-GPU §6); no new panfrost faults, no
`PLL_G3D not locked`.

Result (kiosk instead of glmark2): with Chromium stopped, G3D `off-0`,
GPU `suspended` at 260 MHz; back `on`/`active` within 3 s of resuming
it. G3D total idle time 160 s in a 5-minute boot with the kiosk. One
`js fault ... DATA_INVALID_FAULT` (a known Chromium one, HANDOFF-GPU §7;
the boot before had one too). glmark2 not run.

### A2. Desktop and kiosk

`systemctl start s8-desktop`, use the panel for a few minutes (touch bar,
keyboard, settings applet), then the kiosk on the TV for 10 minutes.

```sh
for i in $(seq 30); do s8-sleep-test gpu | grep -E 'runtime_status|cur_freq'; sleep 2; done
```

Expected: everything draws as before. With a static desktop the GPU is
mostly `suspended`, `gpu cur_freq` 260000000 while suspended, MIF low.
With the kiosk animating it may stay `active`; fine.

Watch for: a frozen screen, `panfrost ... gpu sched timeout`, `js fault`
more often than before (HANDOFF-GPU §7 lists the known Chromium ones).

Result:

### A3. Power

With `s8-dock-diag` or the panel-only quiet measurement from HANDOFF-CPU
§8: desktop idle, compare `power/control` = `auto` against `on`. Expected
about 0.02 W (the hand test, HANDOFF-GPU §7); more if the MIF vote used to
stay high after GPU bursts.

Result:

### A4. Thermal while the GPU sleeps

IPA (0062) has the GPU as an actor and changes its maximum while it may be
asleep; the devfreq core now holds such changes until resume (0067).
Kiosk running, check no ACPM or devfreq error shows up:

```sh
dmesg | grep -iE 'acpm|devfreq|g3d' | tail
```

Result:

---

## Part B: s2idle (0069-0071, config)

`CONFIG_SUSPEND` is on: `echo mem > /sys/power/state` (or `systemctl
suspend`) freezes tasks, suspends devices and idles the CPUs in their
deepest cpuidle state until a wakeup interrupt. Nothing loses power, so it
only saves what drivers turn off. Wakeup sources: the power key and the
Bixby key (gpio-keys), the USB-C chip (plug/unplug, patch 0071).

Built-in safeties:

- **The charger refuses to sleep while a charger or USB cable is
  plugged in** (the charge limit, temperature pause and charger watchdog
  run from its poll). `s8-sleep-test -c ...` allows it for one run.
- **UFS keeps its link and the device active** (hibern8 is untested on
  this host); the root filesystem should not notice the sleep.
- Nothing suspends by itself: logind ignores the power key and has no
  idle action, sway runs no swayidle.

Notes:

- USB network (ssh over the cable) drops while the gadget is suspended
  and comes back after resume. Use Wi-Fi ssh for B3-B4, or keep `dmesg -w`
  running over USB and accept the gap.
- Wi-Fi (brcmfmac over PCIe) has suspend code but the PCIe host has
  none: it may not survive. If B2 shows it failing, see B5.
- The power key that wakes the phone also reaches `s8-displayd` (display
  on/off toggle).

### B1. pm_test freezer and devices (cable allowed)

```sh
s8-sleep-test -c freezer
s8-sleep-test -c devices
```

Each returns after about 5 s. Expected: `result: ok`, `fail 0`,
`last_failed_dev` empty, the system (display, touch, USB network, Wi-Fi,
GPU) works afterwards. Paste the whole output; the slowest devices list
says what to look at.

If `devices` fails: `last_failed_dev` names the driver; report it.

Result:

### B2. pm_test platform (noirq phase too)

```sh
s8-sleep-test -c platform
ping -c3 <your router>; ls /; s8-sleep-test gpu
```

Expected as B1. Then check each block once: panel on/off with the power
key, touch, TV hotplug, USB host (a stick on the hub), Wi-Fi.

Result:

### B3. Real s2idle on battery

No cable plugged in, ssh over Wi-Fi (or run it on the phone's terminal):

```sh
s8-sleep-test sleep          # then press the power key after ~30 s
```

Expected: the phone sleeps (screen as it was: turn the panel off first
with the power key if you want it dark), the power key wakes it,
`result: ok after ~30 s`, `last wakeup` = the gpio-keys IRQ. Everything
works afterwards.

Also try waking by plugging the USB-C cable (s2mm005 IRQ).

Result:

### B4. Power while asleep

Battery current from the fuel gauge before and after:

```sh
B=/sys/class/power_supply/max77865-battery
cat $B/current_now $B/voltage_now      # awake, panel off, idle
# sleep 5 min with s8-sleep-test sleep, wake, then:
cat $B/current_avg 2>/dev/null; cat $B/charge_counter 2>/dev/null
```

The gauge averages over minutes: compare `capacity`/`charge_counter`
across a 30-minute sleep against 30 minutes awake with the panel off.

Result:

### B5. If something fails

- A driver refuses or errors: `last_failed_dev`; unbind it before
  sleeping to confirm (`echo <dev> > /sys/bus/.../drivers/<drv>/unbind`).
- Wi-Fi gone after resume: `systemctl restart brcmfmac-bind` (rebind); a
  systemd-sleep hook can unbind it before sleep later.
- Hang on suspend or resume: Vol Down + Power. Then try `freezer`, then
  `devices` again to find the stage; `pm_print_times` lines show the last
  device (keep `dmesg -w` on a second ssh).
- To keep systemd from ever suspending: `systemctl mask sleep.target
  suspend.target` (writing `/sys/power/state` by hand still works).

Result:
