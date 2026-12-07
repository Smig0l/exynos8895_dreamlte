# Handoff: Galaxy S8 (dreamlte) mainline — USB-C host, OTG and PD (goal 3)

Goal 3 without HDMI and without USB 3: the USB-C port switches between
**gadget** (NCM link to the PC, as before) and **host** (keyboard, mouse,
USB sticks, USB Ethernet), on its own, from what is plugged in. The phone
gives 5 V to OTG devices and takes power from a PD hub/charger.

## What was added (2026-12-07)

Kernel patches:

| patch | what |
|---|---|
| 0020 phy-exynos5-usbdrd: exynos8895 host mode | `.set_mode`: host = D+/D- pull-downs, no external VBUS-valid, vendor host HS tuning (TXVREF 1, PREEMP 0, COMPDIS 7, SQRX 3); device = the old values |
| 0021 power: supply: max77865: OTG VBUS regulator | regulator `usb-otg-vbus` (DT `pmic@66/regulators/usb-otg-vbus`): vendor `max77865_set_otg()` sequence (OTG ILIM 1.5 A, CNFG_11 = 0x16 = 5.02 V, BOOST then OTG bit in CNFG_00). The charge limit leaves CNFG_00 alone while OTG is on, and the charger reports `online=0` then |
| 0022 usb: typec: add s2mm005 | new driver for the Samsung S2MM005 CCIC (I2C 0x33 on hsi2c_30, IRQ gpa1-7 falling). Reads FUNC_STATE / LP_STATE / status block on each IRQ, sets the dwc3 role switch, VBUS, typec port roles and opmode. Logs source PDOs |
| 0023 arm64: dts: dreamlte: USB-C dual role | USI12 in I2C1 mode, hsi2c_30 + `typec@33` with a `usb-c-connector` (graph to dwc3, `vbus-supply`), dwc3 `dr_mode = "otg"`, `usb-role-switch`, default role peripheral, OTG regulator node |

Config (`scripts/config-dreamlte.sh`): `USB` (host stack), dwc3 dual role,
xHCI platform, `USB_ROLE_SWITCH`, `TYPEC` + `TYPEC_S2MM005`, HID (generic,
multitouch, Logitech Unifying/Bolt with HIDRAW, Microsoft, Apple),
`USB_STORAGE` + UAS, USB Ethernet: CDC ECM/NCM/EEM, Realtek r8152/r8153/r8156,
ASIX AX8817x/AX88179. Speed stays USB 2.0 (480 Mbit/s): `maximum-speed =
"high-speed"`, the SuperSpeed PHY part is not set up (goal 3 step 3).

Userspace:

- `scripts/rootfs-files/70-usb-ethernet.network`: any `en*`/`eth*` link gets
  DHCP, route metric 100 (wired wins over Wi-Fi, which has the default 1024).
- `s8-displayd`: watches `/dev/input` with inotify. USB keyboards and mice
  count as activity (no blanking while typing) and a key press or mouse move
  wakes the display. Only `gpio-keys` is grabbed now (before: any device with
  a power key, which a USB keyboard can have).

## How the roles are decided

The S2MM005 runs its own Type-C/PD firmware. The driver follows Samsung's
logic (`vendor-kernel/drivers/ccic/s2mm005_cc.c` `process_cc_attach()`):

| what is plugged in | PD state | phone power | phone data | VBUS boost |
|---|---|---|---|---|
| PC / wall charger (Rp) | SNK_* (15-25) | sink | device (gadget, NCM) | off |
| OTG adapter, unpowered hub (Rd) | SRC_* (1-14) | source | host | **on** |
| PD hub with charger (Rp, then DR_Swap) | SNK_Ready (21) | sink | device → **host** after the hub's DR_Swap | off |
| nothing | 0 | - | dwc3 default = peripheral | off |

A DR_Swap interrupt flips the data role (as the vendor driver does). The
driver also logs the chip's own IS_DFP bit next to it, to check on hardware
whether that bit could replace the flip logic.

At probe it sends the same two commands as Samsung's driver: auto low power
enable (`0f 06`) and "normal boot, not LP charging" (`0f 0c 00`). No firmware
update, no alternate modes, water detection only logged.

## Test plan

Image: `out/new-boot-usbc.img` (patches 0001-0023). Keep Wi-Fi ssh
(`root@192.168.43.16`): the NCM link goes away whenever the port is in host
mode.

1. **Boot with the PC cable** (as today). Expect:
   ```
   dmesg | grep -iE 's2mm005|typec|role|usbdrd|otg'
   ```
   `S2MM005 hw ... fw ...` (fw boot byte should be 7), `pe 0->21` or
   similar, `attached as sink/device`. NCM to the PC must still work.
   `cat /sys/kernel/debug/s2mm005` shows the registers;
   `ls /sys/class/typec/` shows `port0` (and `port0-partner`).
2. **Unplug the PC.** Expect `detached`. Plug it back: `attached as
   sink/device`, NCM comes back.
3. **OTG adapter + keyboard (no power on the hub).** Expect `attached as
   source/host`, `VBUS output on`, `OTG VBUS on: 0`, `xhci-hcd ... new USB
   bus`, the keyboard in `lsusb` / `/proc/bus/input/devices`; typing on tty1
   works and the screen does not blank while typing.
   Unplug: `VBUS output off`, back to gadget.
4. **PD hub with its charger plugged in, then the phone.** Expect `sink`
   first, the `source PDO` lines, then `data role swap to host` (the hub
   asks for it). `max77865-charger` `online` = 1, battery charging (or held
   by the charge limit). Then keyboard/mouse/Ethernet on the hub:
   `ip -br addr` shows `enx...` with a DHCP address.
   **If no DR_Swap comes** (phone stays device): note the log lines (`pe`,
   `dfp`, `msg`) — the hub may expect the phone to ask for the swap; that
   would need a DR_Swap request command (not in this driver yet).
5. **Hub charger plugged in while the phone is already on the hub** and
   the other way round (charger pulled): watch for `power role swap` lines,
   VBUS on/off, and that the keyboard keeps working.

What to send back if something fails: `dmesg | grep -iE
's2mm005|typec|dwc3|xhci|usbdrd|max77865|usb '` and `cat
/sys/kernel/debug/s2mm005`.

## Known limits / next steps

- USB 2.0 only. USB 3 (goal 3 step 3) needs the SuperSpeed PHY setup
  (vendor `late_enable` CR-port writes) and the Type-C orientation
  (gpi1-7 / `phy,gpio_phy_port`) for the SS lane mux.
- PD stays at the chip's default request (5 V). 9 V needs the vendor
  `select_pdo` command (`REG_TX_REQUEST_MSG`) and a higher charger input
  limit; not needed while docked.
- The charger input current limit is not raised from the PD contract (the
  MAX77865 keeps 1.5 A).
- No HDMI (DP alt mode), see README goal 3 step 4.

## Status update (2026-12-07, first hardware test of new-boot-usbc.img)

- Chip found: `S2MM005 hw 01.00.00 boot 6, fw 01.00.43 boot 7`, IRQ works.
- Wall charger: sink/device, PD contract (PDO1 5 V 3 A), charger online,
  unplug/replug detected. 
- **PD hub without its charger (Genesys hub) looped**: attach in state 14
  (SRC_Wait_New_Capabilities) → we turned VBUS on → chip "detached" →
  re-attach, every ~550 ms. With i2c-tools (driver unbound) the cause was
  found: the chip waits in state 14 until the AP sends Samsung's USB-manager
  commands `03 31` (alternate mode start) + `03 42` (power negotiation start).
  Then it goes 14 → 1 → 3 (Send_Capabilities); VBUS on there → brief dip to
  0 → 3 → **6 (SRC_Ready)**, PD Request from the hub, stable.
- Host mode forced by hand (`echo host > /sys/class/usb_role/*/role`) then
  enumerated everything: Genesys USB 3.1 hub **at 5 Gbit/s** (05e3:0626) +
  USB 2.1 hub, USB3 card reader at 5000M (`sde`/`sdf`), Microsoft Nano
  Transceiver (keyboard + mouse as input devices). So SuperSpeed links in
  this plug orientation without the vendor CR-port writes.

Fixes in patches 0021/0022 → `out/new-boot-usbc2.img` (not yet tested):
send `03 31` + `03 42` at probe, after a chip reset, and again if an attach
sits in state 14; VBUS/host only in Samsung's source states 3-7 (+64);
re-read 150 ms after a "detached" read while attached (VBUS-on glitch);
no 100 ms regulator enable_time.

## Status update 2 (2026-12-07): goal 3 (USB 2/3 host, OTG, PD) works

`out/new-boot-usbc2.img` (patches 0001-0023), all tests passed on hardware
with a Genesys USB 3.1 PD hub (card reader, Microsoft Nano Transceiver):

| test | result |
|---|---|
| wall charger | sink/device, PD 5 V 3 A, charger online |
| hub without its charger | 0 → 3 → 6 (SRC_Ready), source/host, VBUS on, hub at 5 Gbit/s, card reader, keyboard + mouse, no loop |
| charger plugged into the hub | PR_Swap (52 → 21): sink + host, PD 5 V 2.5 A, charger online; hub USB 2 side re-enumerates (~1.2 s power hand-over), USB 3 side stays |
| charger pulled from the hub | hub detaches and re-attaches; phone back to source/host in 0.27 s |
| phone plugged into an already powered hub | sink/device → hub's DR_Swap → host (IS_DFP agrees), everything enumerates ~2.3 s after plug-in |
| PC cable | sink/device, UDC configured, usb0 172.16.42.1 back |

`s8-displayd` picks up the hot-plugged keyboard/mouse. The 150 ms detach
re-read did not fire in these tests (the glitch seen by hand did not show
with the vendor command order) but stays as a guard.

Still open: USB 3 in the other plug orientation (lane mux / gpi1-7, not
tested), USB Ethernet not tested (no adapter yet), PD above 5 V, charger
input limit from the PD contract, HDMI.
