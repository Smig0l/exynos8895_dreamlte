# Battery, charger, charge limit, temperature, notification LED (MAX77865)

**Status: works on hardware.** Charger, fuel gauge, charge limit, RGB LED
and `s8-ledd` since 2026-12-07 (patches 0016–0019); battery and charger
temperature from the AP ADC since 2026-12-09 (patches 0058–0060). User
commands are in README "Battery and LED".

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
| Temperature | NTCs on the **AP ADC**, not on the fuel gauge (`thermal_source = ADC`), see "Battery temperature" |

Chip on both phones: `MAX77865 id 0x65, rev 2 ver 0`.

Vendor sources: `vendor-kernel/drivers/mfd/max77865.c`,
`include/linux/mfd/max77865-private.h`,
`drivers/battery_v2/max77865_{charger,fuelgauge}.c`,
`drivers/leds/leds-max77865-rgb.c`,
`arch/arm64/boot/dts/exynos/battery_data_dreamlte_common.dtsi`,
`exynos8895-dreamlte_common.dtsi` (node `max77865@66` on `hsi2c@10970000`).

## Kernel

| Patch | Content |
|---|---|
| 0016 `mfd-add-max77865-core` | `drivers/mfd/max77865.c` + `include/linux/mfd/max77865.h`. Reads the ID, makes 3 regmaps (top, charger, fuel gauge via dummy I2C clients), adds cells `max77865-charger` and `max77865-rgb` |
| 0017 `power-supply-add-max77865-charger` | `drivers/power/supply/max77865_charger.c`: two power supplies, the charge limit, a 5 s poll |
| 0018 `leds-rgb-add-max77865` | `drivers/leds/rgb/leds-max77865-rgb.c`: multicolor LED `rgb:status` with hardware blink |
| 0019 `arm64-dts-…-add-max77865` | USI13 I2C1 mode, `hsi2c_32` on, `pmic@66` |
| 0021 | Charger boost as the `usb-otg-vbus` regulator (see HANDOFF-USBC.md) |
| 0058–0060 | ADC, thermistor zones, temperature in the charger driver (see below) |

Config (`scripts/config-dreamlte.sh`): `MFD_MAX77865`, `CHARGER_MAX77865`,
`LEDS_CLASS_MULTICOLOR`, `LEDS_MAX77865_RGB`, `LEDS_TRIGGER_TIMER`, and for
the temperature `IIO`, `EXYNOS_ADC`, `GENERIC_ADC_THERMAL` (the defconfig IIO
drivers that come back with IIO are disabled again).

If the bus does not answer (`no response at 0x66`): check that USI13 went
into I2C1 mode and that `hsi2c_32` probed (`ls /sys/bus/i2c/devices`).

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
`time_to_empty_avg`, `time_to_full_avg`, `temp` (0.1 °C), `health`, and the
charge limit:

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
  `max77865-charger: INT_OK/DTLS_00..02 …, CNFG_00..12 …`.
- **Poll, no IRQ.** Every 5 s: kick the charger watchdog (CNFG_06 WDTCLR;
  S-Boot **does** enable the watchdog, so the kick is needed), apply the
  limit and the temperature rules, send a uevent when
  online/status/capacity changed.
- **Recharge after "done".** Samsung's init disables the charger's own
  restart threshold (CNFG_01), so after DONE it never restarts by itself.
  Without a limit, the driver toggles CHG when DONE and capacity ≤ 97 %.
- **Unlock.** CNFG_06 CHGPROT = 11 at probe and before writes.
- **Shutdown:** the charge enable bit stays as it is. If the phone powers
  off (halts) on the dock while the limit holds, it stays not charging.
- **Input current limit:** the 2026-12-09 notes say S-Boot leaves 1.0 A,
  while the first phone's probe dump below reads 1.5 A (CNFG_09 0x3c), so
  check the probe log on each unit. Since 2026-12-09
  `90-s8-charge-limit.rules` sets 1.8 A on every source: at 1.0 A the kiosk
  drained the battery on a Raspberry Pi supply. Sources under 1.8 A are
  untested (README "Battery and LED" has the check).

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
blue 15. By hand:

```sh
cd /sys/class/leds/rgb:status
echo "75 0 0" > multi_intensity; echo 255 > brightness   # red
echo "0 7 0" > multi_intensity                           # green
echo timer > trigger; echo 500 > delay_on; echo 5000 > delay_off
echo none > trigger; echo 0 > brightness                 # off
```

Writing `trigger=none` does not clear the brightness when no trigger was
set; write `brightness` 0 as well (the first `s8-ledd` left green on after
unplugging because of this).

## Userspace

| File | Installed to | Does |
|---|---|---|
| `scripts/rootfs-files/s8-ledd.c` | `/usr/local/sbin/s8-ledd` (static) | LED from the battery state |
| `scripts/rootfs-files/s8-ledd.service` | `/etc/systemd/system/` (enabled) | runs it |
| `scripts/rootfs-files/90-s8-charge-limit.rules` | `/etc/udev/rules.d/` | limit 80 / 75 % and input limit 1.8 A at boot |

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
`/run/s8-led`, then `pkill -HUP s8-ledd`; delete it to go back.

## Results on hardware (2026-12-07, first phone)

- Charger registers left by S-Boot: INT_OK 0xdf, DTLS 0xe0 0x32,
  CNFG_00..12 `15 10 1e d9 18 1c 0c 30 ff 3c 14 00 60`. That means: charge +
  buck on, watchdog enabled (CNFG_00 bit 4), CNFG_01 0x10 (no fast charge
  timer, auto restart *enabled*), 1.5 A charge current, 4.35 V, 1.5 A input
  limit.
- Battery: 4.34 V, OCV 4.23 V, current positive while charging (sign right).
- **Scale:** with 1 mAh/LSB the gauge reported 5935 mAh design and 4944 mAh
  full for a 3000 mAh cell. The gauge gets capacity by integrating the
  current, so both share the Rsense scale; 0.5 mAh and 156.25 µA per LSB
  gives ≈2970 mAh design, ≈2470 mAh full. Not yet confirmed: in the
  constant-current phase (below ~80 %) `current_now` should be close to
  `constant_charge_current` (1.5 A) or what the input limit allows.
  `cycle_count` (9) is doubtful.
- Limit: 80/75 at 94 % → `charging disabled`, Not charging, battery current
  0, phone running from the charger. end = 100 → Charging (Fast);
  `inhibit-charge` → off.
- Plug/unplug: `online` and the status follow within one poll (≤ 5 s);
  DTLS_00 0xe0 ↔ 0x80, INT_OK 0xdf ↔ 0x9f.
- LED: red while charging, green at the limit, off ~2–4 s after unplug.

## Battery temperature (patches 0058–0060)

The thermistors are on the AP's general-purpose ADC (0x15B70000, SPI 104,
vendor `samsung,exynos-adc-v3`), not on the MAX77865. Vendor battery DT
(all dreamlte revisions): channel 1 = battery (`adc-temp`), 3 = next to the
charger (`adc-chg-temp`), 4 = wireless coil; channel 0 is the AP board
thermistor, 2 the PA. One table for all (`battery,temp_table_adc/_data`):
ADC 294 → 90 °C … 3686 → −20 °C.

ADC by hand with devmem: CON1 = 4, then 2 (out of reset), CON2 = 0x60 |
channel, INT_ST = 1, CON1 = 3 (start), result at +0x08 (bit 31 valid, 12
bits; +0x0C = sum of 64 samples). Docked, charging, kiosk running: channel 1
read 969 ≈ **52 °C**, channel 3 547 ≈ **71 °C**, while the battery was still
charging. The vendor stops charging at 50 °C (resumes below 45 °C) and cuts
the charge input above 46 °C at the charger thermistor.

The fuel gauge Temp register (0x08) read 26.9 °C, but Config (0x1D) = 0x0314
has TEX (bit 8) set: the host is expected to write that value, so it was
stale.

| Patch | What |
|---|---|
| 0058 | exynos_adc: `samsung,exynos8895-adc` (v3 reset sequence, result at +0x08, 12 channels) |
| 0059 | DT: ADC node with a 400 MHz fixed stand-in clock (CMU_BUSC has no driver; claiming CMU_TOP `gout_cmu_busc_bus` would gate the BUSC bus on release), `generic-adc-thermal` sensors on channels 1 and 3 with the vendor table, zones `battery-thermal` (hot 50 °C) and `charger-thermal` (hot 46 °C), `maxim,battery-thermal-zone` on the PMIC |
| 0060 | max77865: `temp` (0.1 °C) and `health` from the zone; charging paused outside 0–50 °C, resumes at 5–45 °C (vendor `temp_*_normal`); the temperature is written to the fuel gauge (TEX) every poll |
| 0063 | max77865: `maxim,charger-thermal-zone`; from 46 °C to 44 °C on the charger thermistor the fast charge current is capped at `hot_charge_ua` (module parameter, default 500 mA), the previous setting restored after. Vendor `chg_high_temp` also drops the input to 1.0 A: not done, the docked kiosk needs more. **Untested on the phone** (docs/TESTPLAN-DOCKED.md §4) |

Results on phone 2 (docked, kiosk on the TV):

| Check | Result |
|---|---|
| Boot log | ADC probes (dummy vdd supply, fine); "battery temperature from battery-thermal, also written to the fuel gauge"; at 6 s "battery at 52 C: charging paused" |
| Zones | battery-thermal 51.8 °C, charger-thermal 69.9 °C (raw 973 / 559, same as devmem); hwmon `battery_thermal`, `charger_thermal`; IIO devices for the ADC and both sensors |
| Battery supply | temp 518, health Overheat, status Not charging, battery current 0 (system runs from the input) |
| Fuel gauge Temp (`i2cget -f -y 2 0x36 0x08 w`) | 0x33a4 = 51.6 °C, then 51.3 °C 6 s later: follows the zone |
| Resume path | `emul_temp` 40 °C on battery-thermal: "charging resumed", health Good, +565 mA; emulation off: paused again at 51 °C within one poll |
| Cool-down (table check near room temperature) | not done yet |

While docked with the kiosk the battery sits above 50 °C, so it does not
charge until it cools below 45 °C; the system still runs from the adapter.
So 0063 matters only while the battery is cool enough to charge: the
charger's own heat docked comes from feeding the system (~5 W through the
buck), and only a lower system power reduces that (HANDOFF-CPU.md §8.6).

## Open items

- Cool-down check of the temperature table (battery near room temperature).
- Charger-temperature **input** limit (vendor `chg_high_temp` 46 °C →
  1.0 A input): left out, see 0063; `s8-ledd` showing "too hot"; the
  wireless coil and AP thermistors.
- **Interrupts** (gpa1-6) instead of polling.
- **Cable type** (USB vs. charger, BC1.2 via the MUIC; PD needs the S2MM005
  CCIC). Long term: set the input limit from the PD/Rp current the CCIC
  reports, when the source advertises it honestly. Until then: does the
  MAX77865 input voltage regulation back off on sources under 1.8 A, or does
  the source's overload protection cut out (replug loop)?
- **Fuel gauge model** is the one Android/S-Boot loaded; the driver does
  not reload it after a battery disconnect.
- Haptics (vibrator) and the MUIC are not used.
