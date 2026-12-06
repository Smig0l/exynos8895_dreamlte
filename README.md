# Mainline Linux + Debian on the Samsung Galaxy S8 (Exynos 8895)

This project runs a mainline Linux kernel (7.4-rc5) and Debian trixie on the
Samsung Galaxy S8, international model **SM-G950F** ("dreamlte",
Exynos 8895). It boots from the stock Samsung bootloader with no bootloader
replacement, through [uniLoader](https://github.com/ivoszbg/uniLoader) packed
into a normal Android `boot.img`.

All kernel and uniLoader changes are kept as patch files in `patches/`, on
top of clean upstream checkouts.

## Status (2026-12-06)

| Area | Status | Notes |
|---|---|---|
| Boot via uniLoader | ✅ works | S-Boot → `boot.img` → uniLoader → mainline Image + dtb + initramfs |
| CPUs / RAM | ✅ works | 8 cores, 4 GB |
| Display | ✅ works | simpledrm on the framebuffer S-Boot sets up (no GPU/DRM driver) |
| Touchscreen | ✅ works | s6sy761 |
| Buttons | ✅ works | gpio-keys |
| USB gadget | ✅ works | CDC NCM network (always on) + CDC ACM serial (optional, off by default) |
| microSD | ✅ works | High speed (≈41 MHz). No UHS: no driver to switch the I/O voltage |
| **Debian on internal UFS** | ✅ boots | trixie arm64 on USERDATA (sda24), the default root since 2026-12-06. See [Internal UFS](#internal-ufs) |
| Debian on SD | ✅ boots (fallback) | SD partition 2; used when the UFS root is missing/broken, or with `s8.root=sd` |
| Wi-Fi (BCM4361, PCIe) | ✅ works, with vendor quirks | Scans and joins WPA2, DHCP, DNS, NTP, apt. See [Wi-Fi quirks](#wi-fi-quirks) |
| **Internal UFS** | ✅ works, HS-G3 x2 | Patches 0007–0010, probed at boot, all LUNs/partitions visible. Everything except USERDATA kept read-only by a udev rule |
| Bluetooth, audio, modem, camera, GPU, sensors | ❌ not started | |
| Battery / charging driver | ❌ not started | Charging is left to the hardware defaults |
| PMIC (S2MPS17) driver | ❌ none | uniLoader sets the few LDOs we need before Linux starts |
| RTC | ❌ none | Clock comes from NTP once networked |
| Suspend / runtime PM | ❌ none | |

Detailed engineering notes per subsystem are in the handoff files:

| File | Covers |
|---|---|
| [HANDOFF-USB.md](docs/HANDOFF-USB.md) | Workspace layout, build/repack flow, USB PHY + dwc3 bring-up, LDO6/LDO10, optional serial |
| [HANDOFF-SDCARD.md](docs/HANDOFF-SDCARD.md) | SD card power fix, Debian rootfs, card layout |
| [HANDOFF-WIFI.md](docs/HANDOFF-WIFI.md) | Exynos 8895 PCIe host, brcmfmac BCM4361, firmware, Wi-Fi setup |
| [HANDOFF-UFS.md](docs/HANDOFF-UFS.md) | Internal UFS: vendor references, driver choices (patches 0007–0010), bring-up history, read-only setup, Debian on USERDATA |

## Next goals

The phone is mostly used **docked** (on external power), in **portrait only**
(landscape is not a goal).

1. **Screen dimming and display on/off.** Today the AMOLED panel stays at the
   brightness S-Boot left it, and it can never be turned off: no
   `/sys/class/backlight` device, no blanking. This wastes power and risks
   OLED burn-in from static content.
   - Hardware: Samsung **S6E3HA6** panel ("dream1") on the Exynos 8895 DECON
     + DSIM (command mode). Brightness and display on/off are MIPI DCS
     commands sent over DSI, not a PWM backlight. Vendor references:
     `vendor-kernel/drivers/video/fbdev/exynos/panel/` (s6e3ha6, panel_bl,
     dimming) and `.../dpu/`.
   - Cheap path to try first: keep simpledrm, and send a few DCS commands
     (brightness `0x51`, display off/on `0x28`/`0x29`, sleep in/out) through
     the DSIM that S-Boot already configured. Expose them as a small
     backlight-class driver, so `/sys/class/backlight` and normal
     blanking tools work.
   - Full path (large job): an 8895 DECON/DSIM DRM driver plus an S6E3HA6
     panel driver. Mainline has no driver for either.
2. **Battery level and charging control.** The charger and fuel gauge are in
   the **MAX77865** (I2C 0x66, also MUIC/haptics/RGB LED); no driver yet.
   - Goal: a `power_supply` battery with capacity, voltage, current and
     status; charger online/offline; temperature if it is available.
   - Because the phone sits docked, the most useful control is a **charge
     limit** (stop at ~60–80 % and resume below a threshold) to avoid keeping
     the cell at 100 % and swelling it. Then charge current limits.
   - Vendor references: `vendor-kernel/drivers/mfd/max77865*.c`,
     `drivers/battery_v2/max77865_{charger,fuelgauge}.c`,
     `battery_data_dreamlte_*.dtsi`. Mainline starting points to compare:
     `max77705_charger.c` (similar Samsung Maxim family), `max17042_battery.c`
     (Maxim ModelGauge fuel gauges).
3. **USB-C dock / multiport adapter: USB host, keyboard + mouse, Ethernet,
   PD charging, HDMI.** None of this works today. The USB port is
   peripheral-only (`dr_mode = "peripheral"`, high-speed, used for the NCM
   link to the PC). The kernel has no xHCI host, `CONFIG_HID` and
   `CONFIG_TYPEC` are off, there are no USB Ethernet drivers, and there is no
   Type-C/PD driver.
   - Hardware: **S2MM005** Type-C/PD controller ("CCIC", I2C, IRQ gpa1-7,
     runs its own PD firmware). USB 2.0 lines go through the **MAX77865**
     MUIC. SuperSpeed lines go to the USB3/DP combo PHY. The DisplayPort
     AUX channel uses the SBU pins. Mainline only has the
     `usb-connector.yaml` binding example for this layout, no driver.
     Vendor references: `vendor-kernel/drivers/ccic/s2mm005.c`,
     `ccic_alternate.c` (DP alt mode), `arch/arm64/boot/dts/exynos/ccic-s2mm005_01.dtsi`.
   - Steps, cheapest first:
     1. **Host mode, USB 2.0:** dwc3 host/OTG + `USB_XHCI_HCD`, `HID`,
        `USB_HID`, `HID_GENERIC`, `USB_STORAGE`, hub support. Ethernet:
        `USB_NET_CDCETHER`/`CDC_NCM`, `USB_RTL8152`, `USB_NET_AX88179_178A`
        (cover most adapters). First test with `dr_mode = "host"` set by
        hand, at the cost of losing the NCM gadget link while testing (use
        Wi-Fi ssh).
     2. **Power and roles:** a plain OTG adapter needs the phone to supply
        VBUS (MAX77865 OTG boost, needs that driver; see goal 2). A **PD**
        dock powers the phone, but then the phone has to be sink + host
        (data role swap). That needs an S2MM005 driver that hooks into
        `typec` and `usb-role-switch` (and switches between gadget and host
        automatically). Charging from the dock depends on goal 2.
     3. **USB 3 (5 Gbit/s):** enable the SuperSpeed part of the PHY (the
        skipped `late_enable` CR-port writes, see docs/HANDOFF-USB.md). Needed
        for gigabit Ethernet at full speed.
     4. **HDMI (DisplayPort alt mode): large job.** It needs DP alt mode
        entry through the S2MM005, the 8895 DisplayPort controller + PHY
        (`vendor-kernel/drivers/video/fbdev/exynos/dpu/displayport*`), and
        a DECON output to drive it, so it mostly depends on the full
        display driver from goal 1. simpledrm can't drive it.
4. **Later: on-screen keyboard / touch UI.** Touch already works at the evdev
   level. Plan: a minimal Wayland session (cage or sway with
   `WLR_RENDERER=pixman`, foot, wvkbd) with a black theme. For the text
   console: `INPUT_MISC` + `INPUT_UINPUT` and `FONT_TER16x32` in
   `config-dreamlte.sh`. Depends on goal 1 for burn-in protection.

## How it boots

```
S-Boot (Samsung, locked to stock, can't be replaced)
  └─ loads boot.img from UFS (your own boot.img, repacked; header kept)
       └─ "kernel" = uniLoader (with Image, dtb and initramfs embedded)
            ├─ enables PMIC LDOs (touch, USB PHY), unlocks the framebuffer
            ├─ adds initrd + LDO readback values to /chosen in the dtb
            └─ jumps to mainline Linux
                 └─ initramfs /init (busybox)
                      ├─ sets up the USB gadget (NCM, optional ACM), telnetd
                      ├─ UFS partition USERDATA with /etc/s8-ufs-root → switch_root
                      ├─ else SD /dev/mmcblk0p2 → switch_root   (s8.root=sd forces this)
                      └─ fallback: stays in busybox, logs to SD p1 s8-logs/
```

Debian then runs systemd-networkd (usb0 + wlp1s0), ssh and wpa_supplicant.

## Repository layout

In git:

```
README.md
docs/           per-subsystem engineering notes (HANDOFF-*.md)
patches/        kernel patches (*.patch), applied only during the build
patches/uniloader/  uniLoader patches
patches/debug/  bring-up patches, not applied by the build
scripts/        build and setup scripts (see below)
initramfs/init  the initramfs init script
```

Not in git (see `.gitignore`):

```
linux/          torvalds/linux @ d14d00a5fea1 (7.4-rc5+): clean upstream, never edited in place
uniLoader/      ivoszbg/uniLoader @ 667b7696e7fb: clean upstream
busybox/        mirror/busybox @ 1a64f6a20aaf (1.36.1, static arm64 build)
vendor-kernel/  8890q/android_kernel_samsung_universal8895 @ 75a068570871 (lineage-20.0),
                Samsung 4.4 kernel, used only as a register/sequence reference
                (the four above are fetched by scripts/fetch-sources.sh)
repack/         your own stock boot.img backup (never commit it)
firmware/       Wi-Fi blobs copied from your phone (proprietary, never commit)
out/            build output: uniLoader, ramdisk.cpio.gz, new-boot.img,
                debian-rootfs.tar, tools/magiskboot
```

### Patches

| Patch | What it does |
|---|---|
| `0001-phy-exynos5-usbdrd-add-exynos8895.patch` | USB DRD PHY variant (`samsung,exynos8895-usbdrd-phy`), vendor CAL init + tuning, handles the "+4 register shift" on this IP version |
| `0002-usb-dwc3-exynos-add-exynos8895.patch` | dwc3 Exynos glue compatible + clocks |
| `0003-arm64-dts-exynos8895-add-usb.patch` | USB controller + PHY nodes; dreamlte peripheral mode, high speed |
| `0004-arm64-dts-exynos8895-dreamlte-sd-power.patch` | SD card VDD regulator on gpb1-1, UHS disabled |
| `0005-pci-dwc-add-exynos8895-host.patch` | New DWC PCIe glue driver `pcie-exynos8895.c` (channel 0, INTx), WLAN_EN regulator, BAR placement fixups |
| `0006-wifi-brcmfmac-add-bcm4361.patch` | brcmfmac support for BCM4361 (chip 0x4361, PCI 0x441f/0x4420/0x4421) |
| `0007-phy-samsung-ufs-add-exynos8895.patch` | UFS PHY variant (`samsung,exynos8895-ufs-phy`): vendor PMA tables, per-gear HS values, CDR wait |
| `0008-scsi-ufs-exynos-add-exynos8895.patch` | UFS host variant (`samsung,exynos8895-ufs`), FSD-like; EL3 SMU init; `ufs_exynos.max_hs_gear` / `max_lanes` bring-up params |
| `0009-arm64-dts-exynos8895-add-ufs.patch` | UFS host + PHY nodes, dreamlte UFS VCC (gpg0-0) |
| `0010-scsi-ufs-exynos8895-upmcrs-from-unipro.patch` | Power mode change result read from UniPro (8895 doesn't update HCS.UPMCRS), new core `get_upmcrs()` variant op; skip the generic sync pattern mask |
| `debug/0011-…-bringup-debug.patch` | Not applied by the build. UFS bring-up knobs (`probe_enable`, `skip_smc`) and `8895dbg:` markers |
| `uniloader/0001-dreamlte-enable-usb-phy-ldos.patch` | Enables S2MPS17 LDO6/LDO10 (USB PHY supplies), passes values to Linux via `/chosen` |

Patches carry `Assisted-by:` tags and no AI `Signed-off-by:` (per
`Documentation/process/coding-assistants.rst`). Only the human submitter
adds a Signed-off-by.

### Scripts

| Script | Purpose |
|---|---|
| `scripts/fetch-sources.sh` | Shallow-fetches linux, uniLoader, busybox (and with `--with-vendor` the vendor kernel) at the pinned commits |
| `scripts/build-busybox.sh` | Static arm64 busybox build (`build-all.sh` runs it when needed) |
| `scripts/config-dreamlte.sh` | Generates the trimmed, all-built-in kernel config in `linux/out/.config` |
| `scripts/build-all.sh` | Applies patches → kernel → initramfs → uniLoader → unapplies patches |
| `scripts/repack.sh` | Puts `out/uniLoader` into your stock `boot.img` (header kept) → `out/new-boot.img`, and checks it. Fetches magiskboot (Magisk v21.4, sha256-checked) on first use |
| `scripts/make-initramfs.sh` | Packs busybox + `initramfs/init` into `out/ramdisk.cpio.gz` |
| `scripts/build-rootfs.sh` | Builds `out/debian-rootfs.tar` (Debian trixie arm64 minbase) with mmdebstrap |
| `scripts/install-wifi-firmware.sh` | Installs the phone's BCM4361 firmware under brcmfmac's file names |
| `scripts/rootfs-files/brcmfmac-bind.service` | Re-binds brcmfmac once the rootfs (and firmware) is mounted |
| `scripts/rootfs-files/60-ufs-readonly.rules` | udev: all UFS partitions read-only except USERDATA (the Debian root) |
| `scripts/ufs-install-rootfs.sh` | Run on the phone: backup of small UFS partitions, then copies the running SD root onto USERDATA |

## Prerequisites

### Build host

Tested on **Debian 13 (trixie) under WSL2** on Windows, 8 cores. A full
kernel build takes about 6 minutes. Any recent Debian/Ubuntu x86_64 machine
works, including a cloud VM: nothing in the build needs the phone or files
from it. About 5 GB of disk is enough (sources are fetched shallow).

```sh
sudo apt install build-essential git bc bison flex libssl-dev libelf-dev \
    gcc-aarch64-linux-gnu device-tree-compiler cpio gzip python3 unzip curl \
    mmdebstrap qemu-user-static binfmt-support \
    dosfstools e2fsprogs \
    picocom telnet openssh-client
```

- `gcc-aarch64-linux-gnu`: cross compiler for kernel, busybox and uniLoader
  (tested with GCC 14.2).
- `mmdebstrap qemu-user-static binfmt-support`: only for building the
  Debian rootfs.
- `adb` (Android platform-tools): only for pulling the Wi-Fi firmware from
  TWRP.
- **magiskboot** to repack `boot.img`: `scripts/repack.sh` downloads
  Magisk v21.4 and checks its sha256 itself. Its x86 `magiskboot` is a static
  i386 binary, so the host kernel needs 32-bit support (default on
  Debian/Ubuntu and WSL2).
- **WSL2 only:** [usbipd-win](https://github.com/dorssel/usbipd-win) on
  Windows to pass the phone (USB gadget) or an SD card reader into WSL:
  `usbipd attach --wsl --busid <BUSID>` from an admin PowerShell. Without it,
  use the phone from Windows directly (COM port / UsbNcm network adapter).

### Phone

- SM-G950F with an **unlocked bootloader** (OEM unlock) and **TWRP**.
- A backup of the stock `boot.img` (TWRP → Backup → Boot; put it at
  `repack/boot.img`). Its header is reused for every image built here. Only
  the repack step needs it, so copy it to the build VM if you repack there.
- Strongly recommended before any experiment: a TWRP backup of **Boot** and
  **EFS** (IMEI/calibration data) stored off the phone.
- A microSD card (tested with a 32 GB card): needed for the first Debian
  install, which is then copied to the internal UFS. Afterwards it is only
  the fallback root and can be removed.
- For Wi-Fi: an intact Android system partition to copy the firmware from.

## Quick start (fresh machine or cloud VM)

```sh
git clone <this repo> s8 && cd s8
sh scripts/fetch-sources.sh                 # linux, uniLoader, busybox at pinned commits
mkdir -p out && mkdir -p out && sh scripts/build-all.sh 2>&1 | tee out/build.log
sh scripts/repack.sh /path/to/stock-boot.img   # → out/new-boot.img
```

Copy `out/new-boot.img` to the phone and flash it (step 6 below).

## Getting the sources

```sh
sh scripts/fetch-sources.sh                 # add --with-vendor for the Samsung reference kernel
```

The commits are pinned in the script; it fetches each one with `--depth 1`.
`linux/` and `uniLoader/` must have **no local changes**. `build-all.sh`
refuses to run otherwise.

## Building

### 1. busybox (once)

```sh
sh scripts/build-busybox.sh
```

`build-all.sh` runs this by itself if `busybox/busybox` does not exist yet.

### 2. Kernel + initramfs + uniLoader

```sh
sh scripts/build-all.sh 2>&1 | tee out/build.log
```

- The kernel config is generated on the first run. After changing
  `scripts/config-dreamlte.sh`, regenerate it with `rm linux/out/.config`
  before building.
- The USB serial console is off by default. To include it:
  `USB_SERIAL=1 sh scripts/build-all.sh`. It can also be enabled with
  `s8.usbserial=1` on the kernel command line, which is set by `CMDLINE` in
  `config-dreamlte.sh`.
- On exit (success or failure), the patches are removed again from
  `linux/` and `uniLoader/`.

Result: `out/uniLoader` (kernel Image, dtb and initramfs embedded).

### 3. Repack into boot.img

```sh
sh scripts/repack.sh repack/boot.img        # → out/new-boot.img (or give a 2nd arg)
```

The script checks the result: `KERNEL_FMT [raw]`, the original `EXTRA_SZ`
(468992 for this phone), and `cat kernel kernel_dtb` identical to
`out/uniLoader`. magiskboot splits off the dtb it finds inside uniLoader;
that is harmless.

### 4. Debian rootfs and SD card

```sh
sudo sh scripts/build-rootfs.sh          # → out/debian-rootfs.tar (~4 min)
                                         # ROOTPW=... to set the root password
```

Card layout: p1 = 1 GiB FAT32 (label `SD`, holds boot images and
`s8-logs/`), p2 = rest, ext4 (label `debian`, rootfs). With the card reader
attached to the PC (**double-check the device name; this erases it**):

```sh
D=/dev/sdX
sudo wipefs -a $D
printf 'label: dos\n,1GiB,c\n,,83\n' | sudo sfdisk $D
sudo mkfs.vfat -F 32 -n SD ${D}1 && sudo mkfs.ext4 -L debian ${D}2
sudo mount ${D}2 /mnt
sudo tar --numeric-owner -xpf out/debian-rootfs.tar -C /mnt
```

### 5. Wi-Fi firmware (proprietary, from your own phone)

The BCM4361 firmware is not in Debian or linux-firmware. Copy it from the
phone's Android system partition and never redistribute it.

```sh
# phone in TWRP, Mount → System:
adb pull /system/vendor/etc/wifi firmware/wifi/
adb shell cat /data/vendor/conn/.cid.info      # e.g. semco_sem_r02j_e32_b0
sudo sh scripts/install-wifi-firmware.sh firmware/wifi/wifi <cid> /mnt
sudo umount /mnt
```

This installs `brcmfmac4361-pcie.bin`,
`brcmfmac4361-pcie.samsung,dreamlte.txt` (+ `brcmfmac4361-pcie.txt`
symlink) and `brcmfmac4361-pcie.clm_blob` into `/lib/firmware/brcm/`.
Other install routes (over ssh, from TWRP) are in docs/HANDOFF-WIFI.md.

### 6. Flash

Copy the image to the phone (or to SD p1), then in TWRP:
**Install → Install Image → select `new-boot.img` → Boot partition**, and
reboot.

To go back to Android: TWRP **Restore → Boot** backup (and Data, since
Debian replaces it once moved to UFS). Force restart: Vol Down + Power for
about 10 s. Recovery: Vol Up + Bixby + Power.

### 7. Move Debian to the internal UFS (optional, erases Android's data)

Boot from the SD card with a current image, then:

```sh
scp scripts/ufs-install-rootfs.sh scripts/rootfs-files/60-ufs-readonly.rules root@172.16.42.1:/root/
ssh root@172.16.42.1
sh /root/ufs-install-rootfs.sh     # backup → type ERASE USERDATA → mkfs + copy
```

Copy the backup it makes (SD p1 `s8-ufs-backup/`: EFS, PARAM, boot LUs, …)
to the PC before confirming. After a reboot `findmnt /` shows `/dev/sda24`.

## Using it

### USB network (always on)

The phone is `172.16.42.1`. Its DHCP server gives the PC `172.16.42.2`.

- **Windows:** the phone shows up as a UsbNcm network adapter.
- **WSL2 (via usbipd):** the interface is `enx025338000002` and WSL does
  not run DHCP on it, so set the address by hand after each attach:
  ```sh
  sudo ip addr add 172.16.42.2/24 dev enx025338000002
  sudo ip link set enx025338000002 up
  ```

Then `ssh root@172.16.42.1` (Debian; default password `s8debian`, change
it), or `telnet 172.16.42.1` when the phone stays in the initramfs.

If built with `USB_SERIAL=1`, there is also a serial console: a COM port on
Windows, or `/dev/ttyACM0` in WSL (`sudo picocom /dev/ttyACM0`). In
Debian, a udev rule starts `serial-getty@ttyGS0` only when that port
exists.

### Wi-Fi

Credentials are configured on the phone only; the rootfs builder does not
store any.

```sh
wpa_passphrase "MySSID" "password" > /etc/wpa_supplicant/wpa_supplicant-wlp1s0.conf
# edit: add  ctrl_interface=DIR=/run/wpa_supplicant GROUP=netdev,
#            update_config=1, country=XX; delete the plain-text #psk line
chmod 600 /etc/wpa_supplicant/wpa_supplicant-wlp1s0.conf
printf '[Match]\nName=wlp1s0\n\n[Network]\nDHCP=yes\n' > /etc/systemd/network/60-wlan.network
systemctl enable --now wpa_supplicant@wlp1s0
systemctl restart systemd-networkd
```

## Known issues and limits

### Wi-Fi quirks

The Wi-Fi works, but the hardware and Samsung's firmware need workarounds:

- **Firmware load timing:** brcmfmac is built in and asks for firmware at
  about 0.7 s, before the rootfs (UFS or SD) is mounted. The first probe fails, with
  a harmless upstream WARN in `brcmf_bus_cancel_reset_work`.
  `brcmfmac-bind.service` binds the device again after `local-fs.target`. A
  kernel-side fix would be firmware in the initramfs, or brcmfmac as a
  module.
- **Tiny PCIe window:** PCIe channel 0 has only 4 MiB of outbound address
  space, config space included. The BCM4361 BARs are placed by PCI fixups
  the way the vendor kernel does it: BAR2 (4 MiB TCM) only partly mapped,
  and BAR0 behind a second, translated window.
- **Firmware variant by module ID:** Samsung ships several firmware/nvram
  pairs. The right one is chosen from the CID in
  `/data/vendor/conn/.cid.info`; this phone has `semco_sem_r02j_e32_b0` →
  `bcmdhd_sta.bin_b0` + `nvram.txt_r02j_b0`.
- **Interrupts and power management:** INTx only (no MSI, like the vendor
  kernel), Gen1 link (Gen2 untested), and no L1 substates, runtime PM or
  OOB host-wake.
- **Log noise:** `WLC_SET_ROAM_TRIGGER error (-52)` (iovar not supported by
  this firmware), and a one-off AER CmpltAbrt at BAR0+0x4c on the first
  firmware load.
- **5 GHz:** not verified yet.

### Other limits

- **microSD:** high speed only, ≈20 MB/s. UHS needs the I/O voltage switched
  3.3 → 1.8 V, which needs an S2MPS17 (Speedy bus) regulator driver.
- **No PMIC driver:** uniLoader enables LDO2/34/35 (SD I/O, touch) and
  LDO6/LDO10 (USB PHY) before Linux starts. Linux sees fixed or dummy
  regulators.
- **No persistent kernel log across reboots:** TWRP runs the vendor kernel,
  which doesn't read mainline's ramoops. Use the USB network, or the
  initramfs fallback that writes to SD p1 `s8-logs/`.
- **Command line:** set at build time (`CONFIG_CMDLINE`) and includes
  `clk_ignore_unused pd_ignore_unused`, because some bus clocks on the
  USB/PCIe paths aren't described yet.
- **USB:** high speed only; SuperSpeed PHY setup (CR-port writes) is skipped.
- Removing the SD card while Debian runs *from it* (fallback boot) crashes
  userspace. With the UFS root it is safe.

## Internal UFS

Works since 2026-12-06: the embedded UFS 2.1 (Samsung KLUCG4J1ED, 64 GB)
runs at HS-G3 x2 and shows up as `sda` (main GPT, 24 Android partitions:
EFS=sda3, BOOT=sda7, RECOVERY=sda8, SYSTEM=sda17, USERDATA=sda24, …) and
`sdb`/`sdc`/`sdd` (bootloader LUs, write-protected by the device). Details
and the bring-up history: [HANDOFF-UFS.md](docs/HANDOFF-UFS.md).

- **Read-only by policy, except USERDATA.** It holds the bootloader, EFS and
  Android. `/etc/udev/rules.d/60-ufs-readonly.rules` sets every UFS partition
  except USERDATA read-only (never the whole `sda`, which would make sda24
  read-only too). Mount with `-o ro`, no fsck/mkfs/parted, and never let a tool
  "repair" the GPT ("Alternate GPT is invalid" is normal on Samsung).
- **Debian runs from UFS (since 2026-12-06, USERDATA = sda24, ext4 label
  `debian-ufs`).** The initramfs boots the GPT partition named USERDATA if it
  carries `/etc/s8-ufs-root`, otherwise the SD card p2 (`s8.root=sd` on the
  command line forces SD). The SD card can be removed.
  `scripts/ufs-install-rootfs.sh` (run on the phone, booted from SD) backs up
  all small UFS partitions to SD p1 `s8-ufs-backup/`, asks for the
  confirmation `ERASE USERDATA`, then formats sda24 (`debian-ufs` label) and
  copies the running root. The udev rule
  (`scripts/rootfs-files/60-ufs-readonly.rules`) keeps every other UFS
  partition read-only. **Don't let TWRP "Format Data" / "Wipe Data"**: that
  is now the Debian root.
- Wi-Fi firmware can now be copied from SYSTEM
  (`mount -o ro /dev/disk/by-partlabel/SYSTEM /mnt`, then `/mnt/vendor/etc/wifi`).
- Command-line knobs from patch 0008 if a board misbehaves:
  `ufs_exynos.max_hs_gear=N`, `ufs_exynos.max_lanes=N`.

## Working rules

- Kernel and uniLoader changes live **only** as files in `patches/` and
  `patches/uniloader/`. Edit in the tree, `git diff > patches/NNNN-name.patch`,
  then `git checkout -- .`.
- New code is written against mainline frameworks. The vendor 4.4 tree is
  only a reference for registers and sequences.
- Proprietary firmware stays local (`firmware/`) and is never committed or
  published.
