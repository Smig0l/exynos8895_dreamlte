#!/bin/sh
# Make a small arm64 config for the Galaxy S8 (dreamlte) on mainline.
# Usage: run from the linux source dir: sh ../scripts/config-dreamlte.sh
set -e
export ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-
P=$(cd "$(dirname "$0")/.." && pwd)
O=${O:-out}

make O=$O defconfig

# Drop every other SoC platform; keep Exynos only.
for p in $(grep -o '^CONFIG_ARCH_[A-Z0-9_]*=y' $O/.config | sed 's/CONFIG_//;s/=y//'); do
  case $p in
    ARCH_EXYNOS|ARCH_HAS_*|ARCH_SUPPORTS_*|ARCH_WANT*|ARCH_USE_*|ARCH_INLINE_*|ARCH_MMAP_*|ARCH_HIBERNATION*|ARCH_SUSPEND*|ARCH_ENABLE_*|ARCH_KEEP_*|ARCH_CORRECT_*|ARCH_PROC_*|ARCH_SELECT_*|ARCH_STACKWALK|ARCH_SPARSEMEM*|ARCH_HAVE_*|ARCH_FORCE_*|ARCH_BINFMT_*|ARCH_DMA_*|ARCH_MHP_*|ARCH_NR_*|ARCH_FLATMEM*) ;;
    *) scripts/config --file $O/.config -d $p ;;
  esac
done

C="scripts/config --file $O/.config"
# Everything built in: uniLoader passes one Image + dtb, no module loading.
$C -d MODULES

# --- Trim subsystems the S8 does not use (yet). Big build-time savers. ---
$C -d VIRTUALIZATION -d KVM -d XEN -d HYPERVISOR_GUEST
$C -d SOUND -d SND -d MEDIA_SUPPORT -d RC_CORE
$C -d BT -d NFC -d WIMAX
$C -d ETHERNET -d CAN -d MDIO_DEVICE -d PHYLIB -d NET_DSA -d ATM -d IEEE802154
$C -d INFINIBAND -d ATA -d MTD -d NVME_CORE -d BLK_DEV_NVME -d MD
$C -d STAGING -d CHROME_PLATFORMS -d SURFACE_PLATFORMS -d REMOTEPROC -d RPMSG
$C -d PWM -d SPMI -d SOUNDWIRE -d SLIMBUS -d INTERCONNECT
$C -d TYPEC -d HID -d INPUT_JOYSTICK -d INPUT_TABLET -d INPUT_MISC
$C -d DRM_NOUVEAU -d DRM_AMDGPU -d DRM_RADEON -d DRM_MSM -d DRM_LIMA
$C -d DRM_ETNAVIV -d DRM_EXYNOS -d DRM_PANEL -d DRM_BRIDGE -d DRM_I2C_NXP_TDA998X
$C -d DRM_V3D -d DRM_VC4 -d DRM_TEGRA -d DRM_ROCKCHIP -d DRM_SUN4I -d DRM_MESON
$C -d DRM_IMX -d DRM_HISI_HIBMC -d DRM_HISI_KIRIN -d DRM_MXSFB -d DRM_RCAR_DU
$C -d DRM_TIDSS -d DRM_PANTHOR -d DRM_POWERVR -d DRM_LOGICVC -d DRM_VIRTIO_GPU
$C -d DRM_NOVA -d NOVA_CORE -d DRM_XE -d DRM_ADP -d DRM_ASAHI -d DRM_MGAG200
$C -d VIRTIO_MENU -d VHOST_MENU -d FIRMWARE_EDID -d SECURITY
$C -d BPF_SYSCALL -d FTRACE -d DEBUG_INFO -d DEBUG_INFO_DWARF5 -d DEBUG_INFO_DWARF4
$C -e DEBUG_INFO_NONE -d KPROBES -d PROFILING -d NFS_FS -d NFSD -d BTRFS_FS -d XFS_FS
$C -d CRYPTO_DEV_QCOM_RNG -d ARM_SMMU -d ARM_SMMU_V3 -d SOC_TI -d QCOM_QMI_HELPERS
$C -d REGULATOR_QCOM_RPMH -d COMMON_CLK_QCOM
$C -d EFI -d ACPI -d HIBERNATION
# System sleep: s2idle only (PSCI v0.1 has no SYSTEM_SUSPEND, so "mem" is
# s2idle too). pm_test for staged tests, pm_print_times/pm_debug_messages.
# HANDOFF-CPU.md §10, TESTPLAN-S2IDLE.md.
$C -e SUSPEND -e PM_DEBUG -e PM_ADVANCED_DEBUG -e PM_SLEEP_DEBUG
$C -d IP_VS -d NET_9P -d IPMI_HANDLER -d FPGA -d VFIO -d SQUASHFS -d GNSS -d EDAC
$C -d WAN -d USB_NET_DRIVERS -d MACSEC -d TUN -d VETH -d MACVLAN -d IPVLAN -d VXLAN
$C -d BRIDGE -d NETFILTER -d NET_SCHED -d WIREGUARD -d BONDING -d DUMMY -d NET_TEAM

# USB dual role (goal 3): gadget (CDC ACM serial + CDC NCM/ECM network via
# configfs) or xHCI host, switched by the S2MM005 Type-C/PD controller
# (patches 0020-0023). VBUS for OTG devices comes from the MAX77865 boost.
$C -e USB_SUPPORT -e USB -e USB_GADGET -e USB_DWC3 -d USB_DWC3_GADGET -d USB_DWC3_HOST -e USB_DWC3_DUAL_ROLE
$C -e USB_XHCI_HCD -e USB_XHCI_PLATFORM -d USB_EHCI_HCD -d USB_OHCI_HCD -d USB_XHCI_PCI
$C -e USB_ROLE_SWITCH -e TYPEC -e TYPEC_S2MM005
$C -d TYPEC_TCPM -d TYPEC_UCSI -d TYPEC_TPS6598X -d TYPEC_HD3SS3220 -d TYPEC_ANX7411 -d TYPEC_RT1719 -d TYPEC_STUSB160X -d TYPEC_WUSB3801
$C -d TYPEC_MUX_FSA4480 -d TYPEC_MUX_GPIO_SBU -d TYPEC_MUX_PI3USB30532 -d TYPEC_MUX_IT5205 -d TYPEC_MUX_NB7VPQ904M -d TYPEC_MUX_PTN36502 -d TYPEC_MUX_WCD939X_USBSS -d TYPEC_MUX_TUSB1046 -d TYPEC_MUX_PS883X
$C -d TYPEC_DP_ALTMODE -d TYPEC_NVIDIA_ALTMODE -d TYPEC_TBT_ALTMODE
# Keyboard, mouse (incl. Logitech Unifying/Bolt receivers), touch panels
$C -e HID_SUPPORT -e HID -e HIDRAW -e HID_GENERIC -e USB_HID -e HID_MULTITOUCH
$C -e HID_LOGITECH -e HID_LOGITECH_DJ -e HID_LOGITECH_HIDPP -e HID_MICROSOFT -e HID_APPLE
# USB sticks/disks, USB Ethernet (CDC ECM/NCM, Realtek r8152/r8153, ASIX)
$C -e USB_STORAGE -e USB_UAS
$C -e USB_NET_DRIVERS -e USB_USBNET -e USB_NET_CDCETHER -e USB_NET_CDC_NCM -e USB_NET_CDC_EEM
$C -e USB_RTL8152 -e USB_NET_AX8817X -e USB_NET_AX88179_178A -e USB_NET_CDC_SUBSET
$C -d USB_NET_SMSC75XX -d USB_NET_SMSC95XX -d USB_NET_NET1080 -d USB_NET_ZAURUS -d USB_NET_MCS7830 -d USB_NET_PLUSB -d USB_NET_RNDIS_HOST
$C -e USB_DWC3_EXYNOS -e PHY_EXYNOS5_USBDRD -e GENERIC_PHY
$C -e NETDEVICES -e NET_CORE -e CONFIGFS_FS -e USB_LIBCOMPOSITE -e USB_CONFIGFS
$C -e USB_CONFIGFS_ACM -e USB_CONFIGFS_NCM -e USB_CONFIGFS_ECM -e USB_CONFIGFS_RNDIS
$C -d USB_G_SERIAL -d USB_ETH -d USB_G_NCM -d USB_MASS_STORAGE -d USB_ZERO -d USB_SNP_UDC_PLAT -d USB_BDC_UDC
$C -e UNIX98_PTYS -e DEVMEM

# Early display and logs (SYSFB_SIMPLEFB needs EFI/x86; simpledrm reads the DT node directly)
$C -e DRM -e DRM_SIMPLEDRM -e FB -e FRAMEBUFFER_CONSOLE -e DRM_FBDEV_EMULATION
# Zero-copy panel KMS (patch 0040): replaces simpledrm at probe, scans out
# CMA buffers. One 1440x2960 XRGB buffer is 17 MB: fbdev + sway's 3-4
# scanout buffers need far more than the 32 MB default.
# exynos8895_decon.enable=0 on the cmdline keeps simpledrm.
$C -e DRM_EXYNOS8895_DECON -e DMA_CMA --set-val CMA_SIZE_MBYTES 256
# DPU sysmmus (patches 0076-0077): the planes read through an IOMMU, so
# Panfrost (shmem) buffers of a fullscreen client can be scanned out
# directly. iommu.passthrough=1 on the cmdline turns translation off again.
$C -e EXYNOS_IOMMU
# Terminus 16x32 console font: fbcon picks it by itself at 1440x2960 (90x92
# characters; 8x16 gave 180x185). fbcon=font:VGA8x16 on the cmdline restores
# 8x16. -k: scripts/config upper-cases symbol names otherwise.
$C -e FONTS -e FONT_8x8 -e FONT_8x16 -k -e FONT_TER16x32
$C -e PSTORE -e PSTORE_RAM -e PSTORE_CONSOLE -e PSTORE_PMSG
# Hangs end in a reboot with a record (README "Next goals" 1, TESTPLAN-CRASHLOG.md):
# the PERIS watchdog (patches 0073-0074), fed by systemd (RuntimeWatchdogSec in
# /etc/systemd/system.conf.d/10-s8-watchdog.conf), resets a hard-frozen SoC;
# soft and hard (buddy: no NMI on this GIC) lockups panic, and a panic reboots
# after 10 s. ramoops keeps the console across the reboot.
$C -e WATCHDOG -e WATCHDOG_CORE -e WATCHDOG_SYSFS -e S3C2410_WATCHDOG
$C -e DEBUG_KERNEL -e SOFTLOCKUP_DETECTOR --set-val BOOTPARAM_SOFTLOCKUP_PANIC 1
$C -e HARDLOCKUP_DETECTOR -e HARDLOCKUP_DETECTOR_PREFER_BUDDY -e BOOTPARAM_HARDLOCKUP_PANIC
$C --set-val PANIC_TIMEOUT 10
# Board pieces present in mainline's dreamlte dts
$C -e PINCTRL_EXYNOS -e PINCTRL_EXYNOS_ARM64 -e EXYNOS_USI -e EXYNOS_CHIPID
$C -e COMMON_CLK_SAMSUNG -e EXYNOS_ARM64_COMMON_CLK
$C -e I2C -e I2C_EXYNOS5 -e INPUT_TOUCHSCREEN -e TOUCHSCREEN_S6SY761
$C -e KEYBOARD_GPIO -e INPUT_EVDEV -e INPUT_KEYBOARD
$C -e REGULATOR -e REGULATOR_FIXED_VOLTAGE
$C -e MMC -e MMC_DW -e MMC_DW_EXYNOS -e MMC_BLOCK
# Internal UFS (HANDOFF-UFS.md): 8895 PHY + host variant + DT (patches 0007-0009).
# No UFS crypto: with OPT_UFSPR_SECURE it would issue gs101 SMC numbers.
# No BSG: keeps userspace (ufs-utils) from writing descriptors/attributes.
$C -e SCSI -e BLK_DEV_SD -e SCSI_UFSHCD -e SCSI_UFSHCD_PLATFORM -e SCSI_UFS_EXYNOS -e PHY_SAMSUNG_UFS
$C -d SCSI_UFS_CRYPTO -d SCSI_UFS_BSG
# Panel brightness + on/off over the S-Boot DSIM (patches 0011-0012).
# Power off that copes with a held power key and a charger (0013-0014);
# reboot is mainline's syscon-reboot (SWRESET).
$C -e BACKLIGHT_CLASS_DEVICE -e BACKLIGHT_S6E3HA6_SBOOT
$C -e POWER_RESET -e POWER_RESET_SYSCON -e POWER_RESET_EXYNOS8895
# MAX77865 PMIC on hsi2c_32 (HANDOFF-BATTERY.md, patches 0016-0019): charger +
# fuel gauge with a charge limit, and the RGB notification LED (timer trigger
# for hardware blinking).
$C -e MFD_MAX77865 -e POWER_SUPPLY -e CHARGER_MAX77865
$C -e NEW_LEDS -e LEDS_CLASS -e LEDS_CLASS_MULTICOLOR -e LEDS_MAX77865_RGB
$C -e LEDS_TRIGGERS -e LEDS_TRIGGER_TIMER
# CPU frequency scaling through the APM firmware (HANDOFF-CPU.md, patches
# 0027-0030): mailbox + ACPM (loads the DVFS plugin, built in from the vendor
# ihex by build-all.sh into out/firmware) + ACPM clocks + cpufreq-dt.
$C -e MAILBOX -e EXYNOS_MBOX -e EXYNOS_ACPM_PROTOCOL -e EXYNOS_ACPM_CLK
$C --set-str EXTRA_FIRMWARE "exynos8895_acpm_dvfs.fw" --set-str EXTRA_FIRMWARE_DIR "$P/out/firmware"
$C -e CPU_FREQ -e CPU_FREQ_STAT -e CPUFREQ_DT -e CPU_FREQ_DEFAULT_GOV_SCHEDUTIL -e CPU_FREQ_GOV_SCHEDUTIL
$C -e CPU_FREQ_GOV_PERFORMANCE -e CPU_FREQ_GOV_POWERSAVE -e CPU_FREQ_GOV_USERSPACE -e CPU_FREQ_GOV_ONDEMAND
$C -e PM_OPP -e ENERGY_MODEL
# Energy Aware Scheduling: capacities + energy model in the DT (patch 0032),
# with schedutil and SCHED_MC (defconfig).
# Thermal (patches 0031, 0033): the 8895 multi-probe TMU driver, DT zones
# polled, step_wise throttling through the cpufreq cooling devices, critical
# trips power off. THERMAL_EMULATION lets a test fake a zone temperature.
# The power allocator (IPA) is built in for the big0 zone (patch 0062); step_wise
# stays the default, udev (90-s8-thermal.rules) switches big0 to IPA.
$C -e THERMAL -e THERMAL_OF -e CPU_THERMAL -e CPU_FREQ_THERMAL -e THERMAL_GOV_STEP_WISE
$C -e THERMAL_DEFAULT_GOV_STEP_WISE -e THERMAL_EMULATION -e EXYNOS8895_THERMAL
$C -e THERMAL_GOV_POWER_ALLOCATOR -e DEVFREQ_THERMAL -e ENERGY_MODEL
$C -d EXYNOS_THERMAL -d EXYNOS_ACPM_THERMAL
# Battery and charger thermistors: Exynos ADC (patch 0058) read by
# generic-adc-thermal zones (0059); the charger driver uses the battery zone.
$C -e IIO -e EXYNOS_ADC -e GENERIC_ADC_THERMAL
# defconfig's IIO drivers come back with IIO (built in, no modules): drop them
$C -d IIO_ST_LSM6DSX -d IIO_ST_MAGN_3AXIS -d KEYBOARD_ADC -d MAX9611 -d MPL3115
$C -d MEDIATEK_MT6359_AUXADC -d SENSORS_ISL29018 -d TI_ADS1015 -d VCNL4000 -d XILINX_XADC
# CPU idle (patch 0034): PSCI core power down, MCT as the broadcast timer
$C -e CPU_IDLE -e CPU_IDLE_GOV_MENU -e CPU_IDLE_GOV_TEO -e DT_IDLE_STATES -e ARM_PSCI_CPUIDLE
# the 8895 firmware needs the PMU core configuration cleared before core
# power down (patch 0035): without it the first idle entry hangs the boot.
# Idle is on from boot via exynos8895_cpupm.idle=1 in CMDLINE below (drop
# it to start with idle disabled and enable it in sysfs). Short test only:
# a long test run (hours, overnight idle) is still needed.
$C -e EXYNOS8895_CPUPM
# GPU (patches 0036-0037): Panfrost on the Mali-G71 MP20, devfreq
# (simple_ondemand, already on) 260-546 MHz through ACPM g3d. No power
# domain yet (S-Boot leaves pd_g3d on). See HANDOFF-GPU.md §0.
$C -e DRM_PANFROST
# Power (HANDOFF-CPU.md §7): unused power domains described in DT
# (patch 0048) go off at late init now that pd_ignore_unused is gone from
# CMDLINE. MIF devfreq (patches 0049-0051): exynos-bus on the ACPM MIF
# clock, passive governor following cpufreq through required-opps.
$C -e EXYNOS_PM_DOMAINS -e PM_DEVFREQ -e DEVFREQ_GOV_PASSIVE -e ARM_EXYNOS_BUS_DEVFREQ
# Netconsole, set up at runtime over usb0 (configfs), to catch logs of hangs
$C -e NETDEVICES -e NETCONSOLE -e NETCONSOLE_DYNAMIC -e CONFIGFS_FS
$C -e PARTITION_ADVANCED -e EFI_PARTITION
# WiFi BCM4361 on PCIe ch0 (HANDOFF-WIFI.md): 8895 PCIe host (patch 0005) + brcmfmac 4361 (patch 0006)
$C -e PCI -e PCI_MSI -e PCIEPORTBUS -e PCIE_DW_HOST -e PCIE_EXYNOS8895 -d PCI_EXYNOS -d PHY_EXYNOS_PCIE
$C -e WIRELESS -e CFG80211 -e RFKILL -e WLAN -e WLAN_VENDOR_BROADCOM
$C -e BRCMFMAC -e BRCMFMAC_PCIE -e BRCMFMAC_PROTO_MSGBUF -e BRCMUTIL
$C -d BRCMSMAC -d BRCMFMAC_SDIO -d BRCMFMAC_USB -d BRCM_TRACING -e BRCMDBG
$C -d WLAN_VENDOR_ATH -d WLAN_VENDOR_INTEL -d WLAN_VENDOR_MEDIATEK -d WLAN_VENDOR_REALTEK -d WLAN_VENDOR_TI
$C -d WLAN_VENDOR_MARVELL -d WLAN_VENDOR_ATMEL -d WLAN_VENDOR_INTERSIL -d WLAN_VENDOR_RALINK -d WLAN_VENDOR_ZYDAS
$C -d WLAN_VENDOR_QUANTENNA -d WLAN_VENDOR_MICROCHIP -d WLAN_VENDOR_PURELIFI -d WLAN_VENDOR_SILABS -d WLAN_VENDOR_ADMTEK -d WLAN_VENDOR_ST
$C -d WLAN_VENDOR_MORSEMICRO -d WLAN_VENDOR_NXP -d WLAN_VENDOR_RSI
$C -d MAC80211 -e BINFMT_MISC
$C -e SERIAL_SAMSUNG -e SERIAL_SAMSUNG_CONSOLE
# Userspace basics for a Debian rootfs on the SD card
$C -e DEVTMPFS -e DEVTMPFS_MOUNT -e EXT4_FS -e VFAT_FS -e EXFAT_FS -e NLS_UTF8 -e NLS_CODEPAGE_437 -e DEBUG_FS -e TMPFS -e BLK_DEV_INITRD -e RD_GZIP
$C -e NAMESPACES -e UTS_NS -e IPC_NS -e PID_NS -e NET_NS -e USER_NS -e CGROUPS -e SYSVIPC
$C -e IKCONFIG -e IKCONFIG_PROC -e PRINTK_TIME
# Default cmdline (used when the dtb has no bootargs): root on SD partition 2
# UFS verified at HS-G3 x2. Bring-up knobs if needed: ufs_exynos.max_hs_gear=N,
# ufs_exynos.max_lanes=N (patch 0008); probe_enable/skip_smc need patches/debug/0011
$C --set-str CMDLINE "console=tty0 root=/dev/mmcblk0p2 rootwait rw loglevel=7 clk_ignore_unused exynos8895_cpupm.idle=1"

make O=$O olddefconfig
