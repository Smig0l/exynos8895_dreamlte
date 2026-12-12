# USB-C: host, OTG, PD roles (S2MM005)

**Status: works since 2026-12-07** (patches 0020–0023, data role at boot
0046). The USB-C port switches by itself between **gadget** (NCM link to
the PC) and **host** (hubs, keyboard, mouse, storage, USB Ethernet), gives
5 V to OTG devices, and takes power from a PD hub/charger while in host
mode. DisplayPort alt mode, lane mux and orientation (0024–0026) are in
HANDOFF-HDMI.md.

## Kernel

| patch | what |
|---|---|
| 0020 phy-exynos5-usbdrd: exynos8895 host mode | `.set_mode`: host = D+/D- pull-downs, no external VBUS-valid, vendor host HS tuning (TXVREF 1, PREEMP 0, COMPDIS 7, SQRX 3); device = the gadget values |
| 0021 power: supply: max77865: OTG VBUS regulator | regulator `usb-otg-vbus` (DT `pmic@66/regulators/usb-otg-vbus`): vendor `max77865_set_otg()` sequence (OTG ILIM 1.5 A, CNFG_11 = 0x16 = 5.02 V, BOOST then OTG bit in CNFG_00). No regulator enable_time. The charge limit leaves CNFG_00 alone while OTG is on, and the charger reports `online=0` then |
| 0022 usb: typec: add s2mm005 | driver for the Samsung S2MM005 CCIC (I2C 0x33 on hsi2c_30, IRQ gpa1-7 falling). Reads FUNC_STATE / LP_STATE / status block on each IRQ, sets the dwc3 role switch, VBUS, typec port roles and opmode. Logs source PDOs. debugfs `/sys/kernel/debug/s2mm005` dumps the registers |
| 0023 arm64: dts: dreamlte: USB-C dual role | USI12 in I2C1 mode, hsi2c_30 + `typec@33` with a `usb-c-connector` (graph to dwc3, `vbus-supply`), dwc3 `dr_mode = "otg"`, `usb-role-switch`, default role peripheral, OTG regulator node |
| 0046 | data role read from the chip, DR_Swap handling: a DP dock attached at boot enters DP mode (HANDOFF-HDMI.md) |

Config (`scripts/config-dreamlte.sh`): `USB` (host stack), dwc3 dual role,
xHCI platform, `USB_ROLE_SWITCH`, `TYPEC` + `TYPEC_S2MM005`, HID (generic,
multitouch, Logitech Unifying/Bolt with HIDRAW, Microsoft, Apple),
`USB_STORAGE` + UAS, USB Ethernet: CDC ECM/NCM/EEM, Realtek
r8152/r8153/r8156, ASIX AX8817x/AX88179.

Userspace: `scripts/rootfs-files/70-usb-ethernet.network` gives any
`en*`/`eth*` link DHCP with route metric 100 (wired wins over Wi-Fi at
1024). `s8-displayd` picks up hot-plugged keyboards and mice
(HANDOFF-DISPLAY.md).

## How the roles are decided

The S2MM005 runs its own Type-C/PD firmware (`S2MM005 hw 01.00.00 boot 6,
fw 01.00.43 boot 7` on this phone). The driver follows Samsung's logic
(`vendor-kernel/drivers/ccic/s2mm005_cc.c` `process_cc_attach()`):

| what is plugged in | PD state | phone power | phone data | VBUS boost |
|---|---|---|---|---|
| PC / wall charger (Rp) | SNK_* (15-25) | sink | device (gadget, NCM) | off |
| OTG adapter, unpowered hub (Rd) | SRC_* (1-14); VBUS and host only in 3-7 (+64) | source | host | **on** |
| PD hub with charger (Rp, then DR_Swap) | SNK_Ready (21) | sink | device → **host** after the hub's DR_Swap | off |
| nothing | 0 | - | dwc3 default = peripheral | off |

A DR_Swap interrupt flips the data role (as the vendor driver does); the
chip's own IS_DFP bit is logged next to it and agreed in every test.

At probe (and after a chip reset) the driver sends Samsung's commands:
auto low power enable (`0f 06`), "normal boot, not LP charging" (`0f 0c
00`), and the USB-manager commands `03 31` (alternate mode start) + `03 42`
(power negotiation start). No firmware update, water detection only
logged.

**Why `03 31` + `03 42` matter (the first bug):** a PD hub without its
charger attached in state 14 (SRC_Wait_New_Capabilities); turning VBUS on
there made the chip report "detached", then re-attach, every ~550 ms. Found
with i2c-tools (driver unbound): the chip waits in state 14 until the AP
sends those two commands; then it goes 14 → 1 → 3 (Send_Capabilities),
VBUS on there → brief dip → 3 → **6 (SRC_Ready)**, PD Request from the
hub, stable. So: the commands are also resent if an attach sits in state
14, VBUS/host only in source states 3-7, and a "detached" read while
attached is re-read after 150 ms (VBUS-on glitch guard; it did not fire
in later tests with the vendor command order).

## Results on hardware (Genesys USB 3.1 PD hub, card reader, Microsoft Nano Transceiver)

| test | result |
|---|---|
| wall charger | sink/device, PD 5 V 3 A (PDO1), charger online, unplug/replug detected |
| hub without its charger | 0 → 3 → 6 (SRC_Ready), source/host, VBUS on, hub (05e3:0626) **at 5 Gbit/s**, USB3 card reader at 5000M, keyboard + mouse, no loop |
| charger plugged into the hub | PR_Swap (52 → 21): sink + host, PD 5 V 2.5 A, charger online; hub USB 2 side re-enumerates (~1.2 s power hand-over), USB 3 side stays |
| charger pulled from the hub | hub detaches and re-attaches; phone back to source/host in 0.27 s |
| phone plugged into an already powered hub | sink/device → hub's DR_Swap → host, everything enumerates ~2.3 s after plug-in |
| PC cable | sink/device, UDC configured, usb0 172.16.42.1 back |

SuperSpeed links without the vendor CR-port writes. The flipped plug
(USB 3 on PHY port 1) works since patch 0024 (5000M with the Anker hub);
the orientation table and lane mux are in HANDOFF-HDMI.md. Keep Wi-Fi ssh for testing: the NCM link goes away whenever the
port is in host mode. Host mode can be forced with
`echo host > /sys/class/usb_role/*/role`.

What to collect if something fails: `dmesg | grep -iE
's2mm005|typec|dwc3|xhci|usbdrd|max77865|usb '`, `cat
/sys/kernel/debug/s2mm005`, `ls /sys/class/typec/`.

## Open items

- USB Ethernet: not tested (no adapter yet).
- PD above 5 V: needs the vendor `select_pdo` command
  (`REG_TX_REQUEST_MSG`) and a higher charger input limit; not needed while
  docked.
- Charger input limit from the PD contract (now a fixed 1.8 A from udev,
  HANDOFF-BATTERY.md).
- If a hub ever expects the phone to ask for DR_Swap (phone stays device),
  that needs a DR_Swap request command, not in the driver.
