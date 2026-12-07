# Handoff: Galaxy S8 (dreamlte) mainline — HDMI over USB-C (goal 3b)

HDMI through a USB-C hub is **DisplayPort alternate mode**: the hub turns a
DP signal into HDMI. Three parts:

1. **S2MM005**: let the firmware enter DP mode, choose the pin assignment,
   follow HPD (monitor plugged) — *done, untested*
2. **USB/DP PHY**: USB 3 on the right PHY port for the plug orientation;
   give the DP lanes away (2 lanes + USB 3, or 4 lanes + USB 2) — *done,
   untested*
3. **Display**: DECON + DisplayPort TX as a DRM/KMS driver for the external
   output (link training, EDID, AUX over SBU with the gpi1-3 / gpe7-5
   switch) — *not started*. Then: console on the monitor (con2fbmap), cage +
   Chromium kiosk.

Parts 1 and 2 can be tested without a monitor (the user has none at the
moment): the hub enters DP mode with HPD low.

## What was added (2026-12-07)

| patch | what |
|---|---|
| 0024 phy-exynos5-usbdrd: exynos8895 orientation + DP lanes | per-variant orientation switch and Type-C mode switch. Orientation picks the PIPE3 port (CC1 → port 0, CC2 → port 1; port 1 gets port 0's clocks + reset, vendor `exynos_cal_ss_enable`). Mux: pin D → the port USB does not use goes to DP (USB 3 stays), C/E → both ports (U3 root port disabled, USB 2 only). A DP port is released with the vendor CR-port overrides (`dp_altmode_set_ss_disable`). Param `phy_exynos5_usbdrd.exynos8895_flip_ss_port` swaps the port mapping |
| 0025 usb: typec: s2mm005: orientation + DP alt mode | orientation from FUNC_STATE (the CC field that reads 2) before the USB role. VDM IRQ (status word 0x44): Discover ID/SVIDs/Modes logged, `03 32` after Discover Modes, pin select `03 30 <pin>` on the first Status Update/Attention (D/B/F if the partner prefers multi-function, else C/E/A first; param `s2mm005.dp_4lane`), mux set on DP Configure, HPD logged. DP port altmode + partner altmode in sysfs; DR_Swap ignored in DP mode; `03 31` resent if AP_REQ says alt mode is off |
| 0026 dts: dreamlte: SS lanes to the PHY | connector `port@1` → PHY `port`; PHY gets `orientation-switch`, `mode-switch` |

Orientation facts measured on hardware (hub without charger):

| plug | gpi1-7 | FUNC_STATE cc1/cc2 | USB 3 PHY port (vendor) |
|---|---|---|---|
| A | 1 | 2/1 | 0 (the only one used before) |
| B | 0 | 1/2 | 1 |

As sink: charger `cc 4/2` / `2/4`, hub with charger `2/1`. The used CC
always reads 2.

## Test plan

Image `out/new-boot-dpalt.img` (patches 0001-0026), also on SD p1
(`/mnt/sdlogs/new-boot-dpalt.img`). Flash with TWRP (Install → Image →
Boot); `new-boot-usbc2.img` is the known-good fallback. Use Wi-Fi ssh.

1. **Boot, nothing plugged.** `dmesg | grep -iE 's2mm005|usbdrd'`: no
   errors about the switch/mux; `ls /sys/class/typec/port0/` shows
   `port0.0` (svid ff01) and an `orientation` file.
2. **Hub without charger, plug A.** Expect `orientation normal (CC1)`, then
   `VDM irq`, `partner xxxx:xxxx`, `SVIDs ff01 ...: DisplayPort`, `DP:
   partner UFP_D ... pins 0x..`, `Enter Mode ff01: ACK`, `DP Status
   Update: ... HPD low`, `DP: pin assignment D` (or C), `DP Configure`,
   PHY `DisplayPort lanes on PHY port(s) 0x2, USB 3 on port 0`.
   `lsusb -t`: card reader still at 5000M with pin D. `cat
   /sys/kernel/debug/s2mm005` shows the DP line.
3. **Same, plug B.** `orientation reverse (CC2)`, PHY `USB 3 on PHY port 1`,
   DP lanes on port 0. Check `lsusb -t` for 5000M (first USB 3 test on
   port 1). If USB 3 fails only here: try
   `echo 1 > /sys/module/phy_exynos5_usbdrd/parameters/exynos8895_flip_ss_port`
   and replug.
4. **4 lanes:** `echo 1 > /sys/module/s2mm005/parameters/dp_4lane`, replug:
   pin C, `port(s) 0x3 ... (disabled)`, the card reader comes back at 480M
   (USB 2 only). Set it back to 0.
5. **Hub with charger** (phone sink, hub DR_Swap): roles as before, plus the
   DP messages after the swap.
6. PC cable: gadget/NCM still works in both orientations.

Send back: `dmesg | grep -iE 's2mm005|usbdrd|dwc3|xhci|usb [0-9]'`, `lsusb -t`,
`cat /sys/kernel/debug/s2mm005`.

If no `VDM irq` line ever shows up: the firmware may wait for something
else (Samsung sends `03 31` from the USB manager once its notifier chain is
ready); compare `ap_req` in the "alternate mode not enabled" line.

## Vendor references

- `vendor-kernel/drivers/ccic/ccic_alternate.c` (VDM flow, pin choice)
- `vendor-kernel/drivers/phy/phy-samsung-usb3-cal.c` (`dp_altmode_*`,
  `exynos_cal_ss_enable`, `exynos_cal_ss_power_down`)
- `vendor-kernel/drivers/phy/phy-exynos-usbdrd.c` (`used_phy_port =
  !gpi1-7`, USB_DP notifier)
- `vendor-kernel/drivers/video/fbdev/exynos/dpu/displayport_*.c`,
  `decon_*.c` (part 3). DT: displayport@11090000, DP PHY at 0x11090904,
  `dp,aux_sw_oe = gpi1-3`, `dp,sbu_sw_sel = gpe7-5`, `dp,usb_con_sel =
  gpi1-7`.

## Status update (2026-12-07): test 1 passed

`new-boot-dpalt.img`, hub without charger, both orientations:

| | plug A (CC1) | plug B (CC2) |
|---|---|---|
| partner | 291a:83d2 (Anker, Genesys inside), SVID ff01 | same |
| DP caps | VDO 0x00000c05: UFP_D plug, pins C+D | same |
| Enter Mode | ACK | ACK |
| Status Update | 0x1a: UFP_D connected, enabled, multi-function, HPD low | same |
| pin / Configure | D / ACK | D / ACK |
| PHY | USB 3 port 0, DP lanes port 1 | USB 3 **port 1**, DP lanes port 0 |
| hub | SuperSpeed (usb 2-1, 2-1.1) | SuperSpeed |

USB 3 in the CC2 orientation (port 1) works for the first time. No CR-port
timeouts. Detach releases the DP lanes (`port(s) 0x0`). The sequence
from plug-in to DP Configure takes about 0.7 s. The partner altmode
appears under `port0-partner` while attached.

Still open: 4-lane test (`dp_4lane`), hub with charger (phone sink + DR_Swap),
PC cable regression; with a monitor: HPD high/IRQ, and whether the lane
mapping is right (only part 3 can show a picture).

## Status update 2 (2026-12-07): 4 lanes, hub with charger

| test | result |
|---|---|
| `dp_4lane=1`, plug A | pin C, `port(s) 0x3 ... (disabled)`: hub and card reader come up at high-speed only, keyboard works. OK |
| `dp_4lane=1`, plug B | pin C, lanes 0x3, but nothing enumerated in the 2.6 s before unplug. **Unclear**: retest with a longer wait |
| hub charger plugged in while attached (plug A) | PR_Swap to sink, PD 5 V 2.5 A; USB 2 side re-enumerates, USB 3 stays, DP state kept. OK |
| phone into a powered hub (plug B) | sink → DR_Swap → host → DP pin D, USB 3 on port 1 at SuperSpeed. **But** DP Configure came during the dwc3 role switch and all 7 CR-port writes on port 0 timed out (DP lanes not released by the USB 3 PHY) |
| PC cable | not seen in the log after the hub tests |

Fix in patch 0024: failed CR-port overrides are retried from a delayed
work (50 ms, then every 100 ms, 20 tries) → `out/new-boot-dpalt2.img`
(also on SD p1), not yet tested. Expect `DisplayPort lanes released on
PHY port 0 (retry)` in the powered-hub case.

## Status update 3 (2026-12-07): parts 1 and 2 done

`new-boot-dpalt2.img`, all on hardware:

| test | plug A | plug B |
|---|---|---|
| hub, no charger: DP pin D + USB 3 | OK | OK (USB 3 on PHY port 1) |
| phone into a powered hub (sink → DR_Swap → host → DP) | OK, CR retry released port 1 after 56 ms | OK, retry released port 0 |
| `dp_4lane=1`: pin C, USB 2 only | OK | OK (USB 2 side up ~1.6 s after Configure) |
| hub charger plugged in while attached (PR_Swap) | OK | - |
| PC cable: NCM, ssh over 172.16.42.1 | OK | OK |

Found: the S2MM005 does not always interrupt on unplug; a replug then
shows up as a power role change (21 → 3). Patch 0025 now re-applies the
orientation if the CC lines change while attached
(`orientation changed without a detach`): `out/new-boot-dpalt3.img`,
tested by the user.

Next: part 3 (DECON + DisplayPort TX DRM driver), needs a monitor.
