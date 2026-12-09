# Handoff: battery, charger, charge limit, notification LED (MAX77865)

Goal 2 of the README: battery level and charging control, plus the
Android-style notification LED. Patches 0016–0019, userspace `s8-ledd` and a
udev rule for the charge limit.

**Status (2026-12-07): works on hardware** (charger, fuel gauge, limit,
LED, `s8-ledd`), including the fuel gauge scale fix (see "Hardware test
results").

## Hardware

The **MAX77865** is the Galaxy S8's companion PMIC (the main PMIC is the
S2MPS17). It holds the USB charger, a ModelGauge fuel gauge, the RGB
notification LED, the haptics driver and the MUIC.

| What | Where |
|---|---|
| Bus | `hsi2c_32` = second I2C channel of USI13 (0x10970000), pins gpe5-6/7. USI13 in `USI_MODE_I2C1` |
| Top level + RGB LED | I2C 0x66 (vendor comments call it 0xCC, 8-bit) |
| Charger | I2C 0x69 (0xD2), registers 0xB0–0xC6 |
| Fuel gauge | I2C 0x36 (0x6C), 16-bit little-endian registers |
| MUIC | I2C 0x25 (0x4A), unused |
| IRQ | gpa1-6, active low (unused: the drivers poll) |
| Fuel gauge scale | 0.5 mAh and 156.25 µA per LSB (measured, see below). The vendor's `fg_resistor = <2>` (5 mΩ) values gave twice that |
| Battery | 3000 mAh Li-ion, float 4.35 V (vendor `chg_float_voltage = <43500>`) |
| Temperature | NTC on an **AP ADC**, not on the fuel gauge (`thermal_source = ADC`). Not available yet |

Vendor sources: `vendor-kernel/drivers/mfd/max77865.c`,
`include/linux/mfd/max77865-private.h`,
`drivers/battery_v2/max77865_{charger,fuelgauge}.c`,
`drivers/leds/leds-max77865-rgb.c`,
`arch/arm64/boot/dts/exynos/battery_data_dreamlte_common.dtsi`,
`exynos8895-dreamlte_common.dtsi` (node `max77865@66` on `hsi2c@10970000`).

## Kernel (patches 0016–0019)

| Patch | Content |
|---|---|
| 0016 `mfd-add-max77865-core` | `drivers/mfd/max77865.c` + `include/linux/mfd/max77865.h`. Reads the ID, makes 3 regmaps (top, charger, fuel gauge via dummy I2C clients), adds cells `max77865-charger` and `max77865-rgb` |
| 0017 `power-supply-add-max77865-charger` | `drivers/power/supply/max77865_charger.c`: two power supplies, the charge limit, a 5 s poll |
| 0018 `leds-rgb-add-max77865` | `drivers/leds/rgb/leds-max77865-rgb.c`: multicolor LED `rgb:status` with hardware blink |
| 0019 `arm64-dts-…-add-max77865` | USI13 I2C1 mode, `hsi2c_32` on, `pmic@66` |

Config (`scripts/config-dreamlte.sh`): `MFD_MAX77865`, `CHARGER_MAX77865`,
`LEDS_CLASS_MULTICOLOR`, `LEDS_MAX77865_RGB`, `LEDS_TRIGGER_TIMER`.

### Charger and battery

`/sys/class/power_supply/max77865-charger/`

| Attribute | Source | Notes |
|---|---|---|
| `online` | DETAILS_00 CHGIN_DTLS == 3 | VBUS valid |
| `status`, `charge_type` | DETAILS_01 CHG_DTLS | 0–2 charging, 3–4 full (top-off/done), else not charging |
| `input_current_limit` | CNFG_09, 25 mA steps | RW, 100 mA–1.8 A |
| `constant_charge_current` | CNFG_02, 50 mA steps | RW, 100 mA–2.15 A |
| `constant_charge_voltage` | CNFG_04, 4.05 V + 12.5 mV steps | RW, 4.05–4.35 V |

`/sys/class/power_supply/max77865-battery/`: `status`, `present`,
`capacity` (RepSOC), `voltage_now/avg/ocv`, `current_now/avg` (positive =
charging), `charge_now/full/full_design`, `cycle_count`,
`time_to_empty_avg`, `time_to_full_avg`, and the charge limit:

| Attribute | Meaning |
|---|---|
| `charge_control_end_threshold` | Stop charging at this capacity (100 = no limit, the kernel default) |
| `charge_control_start_threshold` | Charge again below this. Must be below the end; lowering the end below it moves it to end − 5 |
| `charge_behaviour` | `auto` or `inhibit-charge` |

How the limit works: when the capacity reaches the end threshold the
driver clears CNFG_00 bit 0 (CHG). The buck stays on, so the phone runs
from the charger and the battery rests ("Not charging"). Below the start
threshold it sets the bit again. A new threshold is applied at once.

Other choices:

- **No reprogramming at probe.** Currents, float voltage and timers stay as
  S-Boot left them. The probe logs them:
  `max77865-charger: INT_OK/DTLS_00..02 …, CNFG_00..12 …` (first thing to
  read on the first boot).
- **Poll, no IRQ.** Every 5 s: kick the charger watchdog (CNFG_06 WDTCLR,
  harmless if S-Boot did not enable it), apply the limit, send a uevent
  when online/status/capacity changed.
- **Recharge after "done".** Samsung's init disables the charger's own
  restart threshold (CNFG_01), so after DONE it never restarts by itself.
  Without a limit, the driver toggles CHG when DONE and capacity ≤ 97 %.
- **Unlock.** CNFG_06 CHGPROT = 11 at probe and before writes.
- **Shutdown:** the charge enable bit stays as it is. If the phone powers
  off (halts) on the dock while the limit holds, it stays not charging.

### RGB LED

`/sys/class/leds/rgb:status/` (multicolor): `multi_intensity` = "R G B"
channel currents 0–255, `brightness` 0–255 scales them. Registers: LEDEN
0x30 (2 bits per channel: 0 off, 1 on, 2 blink; channels red 1, green 2,
blue 3, channel 0 unused), LED*n*BRT 0x31+n, LEDRMP 0x36 (set to 0),
LEDBLNK 0x38 (on code high nibble, off code low nibble).

The `timer` trigger blinks in hardware. `delay_on` 100–400 ms by 100,
500–3250 ms by 250; `delay_off` 0.5–4.5 s by 0.5, 5/6/7/8/10/12 s. Values
are rounded to the nearest code and written back. The LED is off at probe
and at shutdown.

Samsung's channel currents (vendor DT ratios × 10): red 75, green 7,
blue 15.

## Userspace

| File | Installed to | Does |
|---|---|---|
| `scripts/rootfs-files/s8-ledd.c` | `/usr/local/sbin/s8-ledd` (static) | LED from the battery state |
| `scripts/rootfs-files/s8-ledd.service` | `/etc/systemd/system/` (enabled) | runs it |
| `scripts/rootfs-files/90-s8-charge-limit.rules` | `/etc/udev/rules.d/` | sets the limit to 80 / 75 % at boot |

`s8-ledd` patterns (Samsung's):

| State | LED |
|---|---|
| Charging | red, solid |
| Full, or held at the charge limit | green, solid |
| On a charger, not charging, below the start threshold (fault) | red, blinking 0.5 s / 0.5 s |
| On battery, ≤ 15 % (`-l`) | red, blinking 0.5 s / 5 s |
| Otherwise | off |

It wakes on uevents (the driver sends one within 5 s of a change), with a
30 s fallback. Override: write `R G B` or `R G B ON_MS OFF_MS` to
`/run/s8-led` (e.g. `echo 0 7 15 500 5000 > /run/s8-led`, a cyan
notification pulse), then `pkill -HUP s8-ledd`; delete it to go back.

## Hardware test plan

Flash `out/new-boot-battery.img` (README step 7). On the phone, with no
binaries installed yet:

```sh
dmesg | grep -i max77865         # id/rev, charger register dump, RepSOC
cd /sys/class/power_supply
grep . max77865-battery/* max77865-charger/* 2>/dev/null
```

Check:

1. `capacity` is close to what Android showed, `voltage_now` 3.5–4.35 V,
   `current_now` positive on the charger and negative on battery
   (otherwise the sign or Rsense is wrong).
2. `online` follows plugging and unplugging (within 5 s).
3. Limit: `echo 50 > max77865-battery/charge_control_end_threshold` (or any
   value below the current capacity). Expect `charging disabled` in dmesg,
   status `Not charging`, `current_now` near 0, and the phone still
   running on the charger. `echo 100 > …` enables charging again.
4. LED:
   ```sh
   cd /sys/class/leds/rgb:status
   echo "75 0 0" > multi_intensity; echo 255 > brightness   # red
   echo "0 7 0" > multi_intensity                           # green
   echo timer > trigger; echo 500 > delay_on; echo 5000 > delay_off
   echo none > trigger                                      # off
   ```
5. Then install the userspace parts:
   ```sh
   scp out/s8-ledd root@172.16.42.1:/usr/local/sbin/
   scp scripts/rootfs-files/s8-ledd.service root@172.16.42.1:/etc/systemd/system/
   scp scripts/rootfs-files/90-s8-charge-limit.rules root@172.16.42.1:/etc/udev/rules.d/
   ssh root@172.16.42.1 'systemctl daemon-reload && systemctl enable --now s8-ledd && udevadm trigger -s power_supply -c add'
   ```

If the bus does not answer (`no response at 0x66`): check that USI13 went
into I2C1 mode and that `hsi2c_32` probed (`ls /sys/bus/i2c/devices`).

## Hardware test results (2026-12-07)

First boot, docked at 93 %:

- `MAX77865 id 0x65, rev 2 ver 0`. Charger registers left by S-Boot:
  INT_OK 0xdf, DTLS 0xe0 0x32, CNFG_00..12
  `15 10 1e d9 18 1c 0c 30 ff 3c 14 00 60`. That means: charge + buck on,
  **watchdog enabled** (CNFG_00 bit 4, so the 5 s kick is needed), CNFG_01
  0x10 (no fast charge timer, auto restart *enabled*), 1.5 A charge
  current, 4.35 V, 1.5 A input limit.
- Battery: 4.34 V, OCV 4.23 V, current positive while charging, so the
  sign is right.
- **Scale:** with 1 mAh/LSB the gauge reported 5935 mAh design and 4944 mAh
  full for a 3000 mAh cell. The gauge gets capacity by integrating the
  current, so both share the Rsense scale. Patch 0017 now uses 0.5 mAh and
  156.25 µA per LSB (≈2970 mAh design, ≈2470 mAh full now). Still to
  confirm: in the constant-current phase (below ~80 %) `current_now`
  should be close to `constant_charge_current` (1.5 A) or to what the input
  limit allows. `cycle_count` (9) is doubtful.
- Limit: the udev rule set 80/75 at 94 %. dmesg `charging disabled`,
  status Not charging, battery current 0, phone running from the charger.
  end = 100 → Charging (Fast); `inhibit-charge` → off; back to 80 → off.
- Plug/unplug: `online` and the status follow within one poll (≤ 5 s);
  DTLS_00 0xe0 ↔ 0x80, INT_OK 0xdf ↔ 0x9f.
- LED: red while charging, green at the limit. First version of `s8-ledd`
  left green on after unplugging, because writing `trigger=none` does not
  clear the brightness when no trigger was set. Fixed (it writes
  brightness 0); unplug → off, replug → green, within ~2–4 s.

## Open items

- **Battery temperature:** needs the Exynos 8895 ADC (thermistor channel
  from the vendor DT) and then writing it to the fuel gauge (CONFIG.TEX=1
  expects the host to). Until then nothing watches temperature in
  software; the charger's own thermal regulation still applies.
- **Interrupts** (gpa1-6) instead of polling.
- **Cable type** (USB vs. charger, BC1.2 via the MUIC; PD needs the
  S2MM005 CCIC). S-Boot leaves the input limit at 1.0 A; since
  2026-12-09 the udev rule sets 1.8 A on every source (the kiosk drained
  the battery at 1.0 A on a Pi supply). Untested on sources under 1.8 A:
  does the MAX77865 input voltage regulation back off, or does the
  source's overload protection cut out (replug loop)? Test procedure in
  README "Battery and LED". Long term: set the limit from the PD/Rp
  current the CCIC reports, when the source advertises it honestly.
- **Fuel gauge model** is the one Android/S-Boot loaded; the driver does
  not reload it after a battery disconnect.
- Haptics (vibrator) and the MUIC are not used.

## Battery temperature (2026-12-09, patches 0058-0060, tested on phone 2: kernel #62)

The thermistors are on the AP's general-purpose ADC (0x15B70000, SPI 104,
vendor `samsung,exynos-adc-v3`), not on the MAX77865. Vendor battery DT
(all dreamlte revisions): channel 1 = battery (`adc-temp`), 3 = next to the
charger (`adc-chg-temp`), 4 = wireless coil; channel 0 is the AP board
thermistor, 2 the PA. One table for all (`battery,temp_table_adc/_data`):
ADC 294 → 90 °C … 3686 → −20 °C.

By hand with devmem (kernel #60, docked, charging, kiosk running): CON1 = 4,
then 2 (out of reset), CON2 = 0x60 | channel, INT_ST = 1, CON1 = 3 (start),
result at +0x08 (bit 31 valid, 12 bits; +0x0C = sum of 64 samples). Channel 1
read 969 ≈ **52 °C** and channel 3 547 ≈ **71 °C**, while the battery was
still charging. The vendor stops charging at 50 °C (resumes below 45 °C) and
cuts the charge input above 46 °C at the charger thermistor.

The fuel gauge Temp register (0x08) read 26.9 °C, but Config (0x1D) = 0x0314
has TEX (bit 8) set: the host writes that value, so it was stale.

| Patch | What |
|---|---|
| 0058 | exynos_adc: `samsung,exynos8895-adc` (v3 reset sequence, result at +0x08, 12 channels) |
| 0059 | DT: ADC node with a 400 MHz fixed stand-in clock (CMU_BUSC has no driver; claiming CMU_TOP `gout_cmu_busc_bus` would gate the BUSC bus on release), `generic-adc-thermal` sensors on channels 1 and 3 with the vendor table, zones `battery-thermal` (hot 50 °C) and `charger-thermal` (hot 46 °C), `maxim,battery-thermal-zone` on the PMIC |
| 0060 | max77865: `temp` (0.1 °C) and `health` from the zone; charging paused outside 0-50 °C, resumes at 5-45 °C (vendor `temp_*_normal`); the temperature is written to the fuel gauge (TEX) every poll |

Config: IIO, EXYNOS_ADC, GENERIC_ADC_THERMAL (and the defconfig IIO drivers
that come back with IIO are disabled again).

Image: `out/new-boot-phone2-battemp.img` (md5 d4a15424a36a32151df76562786cdd4d),
0001-0060, also at `/root/` on phone 2. Fallback: `new-boot-phone2-power4.img` (#60).

Test plan (each ≤60 s):
1. `dmesg | grep -iE "adc|thermal|max77865"`: ADC probes, "battery temperature from battery-thermal, also written to the fuel gauge".
2. `cat /sys/class/thermal/thermal_zone*/type` has battery-thermal and charger-thermal; their temps agree with the devmem reading (~52 / ~71 °C docked).
3. `cat /sys/class/power_supply/max77865-battery/{temp,health,status}`: above 50 °C health Overheat, status Not charging, dmesg "charging paused".
4. Fuel gauge Temp register follows: `i2cget -f -y 2 0x36 0x08 w`.
5. Cold check of the table: after a cool-down, the battery reads near room temperature.

**Results on phone 2, kernel #62** (docked, kiosk on the TV):

| Step | Result |
|---|---|
| 1. Boot log | ADC probes (dummy vdd supply, fine); "battery temperature from battery-thermal, also written to the fuel gauge"; at 6 s "battery at 52 C: charging paused" |
| 2. Zones | battery-thermal 51.8 °C, charger-thermal 69.9 °C (raw 973 / 559, same as the devmem reading); hwmon `battery_thermal`, `charger_thermal`; IIO devices for the ADC and both sensors |
| 3. Battery supply | temp 518, health Overheat, status Not charging, battery current 0 (system runs from the input) |
| 4. Fuel gauge Temp | 0x33a4 = 51.6 °C, then 51.3 °C 6 s later: follows the zone |
| Resume path | `emul_temp` 40 °C on battery-thermal: "charging resumed", health Good, +565 mA; emulation off: paused again at 51 °C within one poll |
| 5. Cool-down | not done (needs the battery to cool for a long time) |
| Regressions | Firefox on DP-1, 12 domains off, 0 DECON2 underruns, 0 failed units |

While docked with the kiosk the battery sits above 50 °C, so it will not
charge until it cools below 45 °C; the system still runs from the adapter.

Still open: the charger-temperature input limit (vendor `chg_high_temp`
46 °C → lower input current), s8-ledd showing "too hot", the wireless coil
and AP thermistors.
