# Test plan: crash logs that survive a reset (patches 0073-0075, uniLoader 0002)

README "Next goals" 1. The docked idle freezes (HANDOFF-CPU.md §6.4, §9.2)
left nothing behind: no panic, the journal misses the last seconds, and the
old ramoops (32 KiB at 0x92000000) had nothing after a warm reboot, not even
a `/dev/kmsg` marker. This series makes a hang end in a reset and finds
memory that survives the reset.

Everything here was written and compile-tested without the phone. Do the
tests in order. Every test says how to undo it without rebuilding.

Write the results into the "Result" lines (or paste the outputs into the
chat) so the defaults can be fixed afterwards.

What changed:

| Piece | What it does |
|---|---|
| uniLoader 0002 | Keeps x0 at entry (S-Boot's dtb) and passes S-Boot's command line on in `/chosen/uniloader,sboot-bootargs`; the whole S-Boot dtb in `uniloader,sboot-dtb-blob`. The command line names the memory S-Boot keeps over a reset (`ess_setup=`, `sec_debug.base=`) |
| 0073, 0074 | Watchdog driver variant `samsung,exynos8895-wdt` and its DT node (PERIS WDT_CLUSTER1 at 0x10060000, PMU bit 24 as in the vendor kernel) |
| 0075 | ramoops 1 MiB, uncached (512 KiB console, 4 × 64 KiB dumps, 128 KiB pmsg); seven 4 KiB **memory probes** (no-map) spread over the DRAM banks |
| config | `S3C2410_WATCHDOG`; panic on soft and hard lockups (buddy detector); a panic reboots after 10 s |
| rootfs | systemd feeds the watchdog (`/etc/systemd/system.conf.d/10-s8-watchdog.conf`, 30 s); `systemd-pstore` copies pstore files to `/var/lib/systemd/pstore/`; `s8-crashlog` |

How a freeze is handled now:

- one CPU stuck with interrupts off → the buddy detector on another CPU
  panics (~10 s); a CPU looping in the kernel → soft lockup panic (~20 s);
  then a panic dump in ramoops and a reboot 10 s later;
- the whole SoC frozen (every CPU, as the docked hangs looked) → nobody feeds
  the watchdog, it resets the phone 30 s later. No dump, but the ramoops
  console has the last kernel lines, **if** that memory survives the reset.

## 0. Before you start

- Build the whole series (`scripts/build-all.sh` builds uniLoader with
  0002, `scripts/repack.sh`). Without a new rootfs, copy by hand:
  `s8-crashlog` → `/usr/local/bin/`, `10-s8-watchdog.conf` →
  `/etc/systemd/system.conf.d/` (create the directory), then
  `systemctl enable systemd-pstore.service` and reboot.
- Keep the previous `boot.img` next to the new one (README §7).
- Forced restart if the phone hangs: Vol Down + Power for about 10 s.
- **Upload mode.** With a high debug level, S-Boot may stop in Samsung's
  "Upload mode" (RAM dump screen) after a watchdog reset or a kernel
  panic, instead of booting. Leave it with Vol Down + Power (forced
  restart). Step 1 shows the debug level (`androidboot.debug_level`:
  0x4f4c LOW, 0x494d MID, 0x4948 HIGH).

Escape hatches:

- watchdog: `RuntimeWatchdogSec=off` in `10-s8-watchdog.conf`, then
  `systemctl daemon-reexec` (nothing arms it then; the driver stops a
  watchdog S-Boot left running, `tmr_atboot=0` by default). If the phone
  resets on its own every ~30 s, boot the old `boot.img` and paste the
  journal of the boot before (`journalctl -b -1 | tail -50`).
- panic on lockups: `nosoftlockup nowatchdog` on the kernel command line,
  or `sysctl kernel.softlockup_panic=0 kernel.hardlockup_panic=0`.
- reboot after panic: `sysctl kernel.panic=0` (stays in the panic).

## 1. What S-Boot passes, and boot checks

```sh
s8-crashlog status
s8-crashlog sboot-dtb /root/sboot.dtb && dtc -I dtb -O dts /root/sboot.dtb > /root/sboot.dts
grep -nE 'reserved-memory|ess|sec_debug|ramoops|@8|@9' /root/sboot.dts | head -60
```

(`dtc` is in the `device-tree-compiler` package; or copy
`/root/sboot.dtb` to the PC.)

Expected:

- `dtb: ok` and a `bootargs:` line with `ess_setup=...`. If it says
  `x0 is not a RAM address` or `overwritten`, paste the x0-x3 values:
  then S-Boot's dtb lives somewhere uniLoader overwrites, and the next
  try reads it before the relocation;
- `watchdog0` with `identity: s3c2410_wdt`, `state: active`,
  `timeout: 30` (systemd), `last reset was not the watchdog`;
- dmesg: `ramoops: using 0x100000@0x92000000`, `reserved mem: ...
  memprobe@...` seven times, no `persistent_ram` errors;
- memory probes: each `zeroed` or `overwritten` (nothing armed yet), none
  `cannot map`.

Result (2026-12-14, phone 2 docked, kernels #71-#73): `dtb: ok`, x0 =
0x8a000000; bootargs carry `ess_setup=0x91200000`,
`sec_debug.base=0x100000@0x92286000`, `sec_avc_log=0x40000@0x92202000`,
`auto_summary_log=0x10000@0x92388000`; debug level 0x4f4c LOW (no Upload
mode seen in any test). ramoops `0x100000@0x92000000`, seven memprobes
reserved. Two bugs found and fixed:
- **#71: any `/dev/pmsg0` write oopsed** (alignment fault in
  `persistent_ram_update_user`): `unbuffered` maps ramoops as Device
  memory, and copy_from_user writes unaligned. 0075 now keeps the default
  write-combine mapping. The oopsed writers stayed in D state and held up
  the next shutdown for ~12 min.
- watchdog sysfs (`identity`, `timeout`, `bootstatus`) was missing:
  `WATCHDOG_SYSFS` added to the config.
- `RebootWatchdogSec=2min` is refused (EINVAL, max_timeout is 82 s):
  set to 80 s.

## 2. Warm reboot

```sh
s8-crashlog test warm         # arms the probes + ramoops marker, reboots
# after the boot:
s8-crashlog check
```

What to look for: which probes say `KEPT`; whether the `pmsg` and
`console` markers are `FOUND` (ramoops at 0x92000000 survived). A probe
that is `overwritten` with a pattern is memory S-Boot uses itself.

Result: probes KEPT except `b0000000` (zeroed by S-Boot on every reset);
pmsg marker FOUND. The old 32 KiB ramoops also survived the #62 -> #69
warm reboot (console-ramoops-0 recovered).
Note: the short console records here (only the shutdown lines) were not
the zap: the initramfs left the console loglevel at 1 (see test 4).

## 3. Panic

```sh
s8-crashlog test panic        # sysrq c: kernel panic, reboot after 10 s
# after the boot (or after leaving Upload mode):
s8-crashlog check
```

Expected if ramoops survives: a `dmesg-ramoops-0` with the panic trace
(`sysrq: Trigger a crash`) in `/var/lib/systemd/pstore/`.

Result: OK. `dmesg-ramoops-0` (panic trace) and the console record both
FOUND, reboot 10 s after the panic, no Upload mode, probes KEPT as above.

## 4. Watchdog reset (what a frozen SoC does)

```sh
s8-crashlog test wdt          # systemd lets go of the watchdog, the script
                              # sets 10 s and stops feeding it
# after the boot:
s8-crashlog check             # "last reset was the WATCHDOG"
```

If `busctl set-property` is refused (older systemd), set
`RuntimeWatchdogSec=off` in `10-s8-watchdog.conf`, `systemctl
daemon-reexec`, and run the test again.

If nothing happens within ~20 s the reset is masked or goes to another
block: force a restart, then paste `s8-crashlog status` (it prints the PMU
registers RST_STAT 0x404, DISABLE_WDT 0x408 and MASK_WDT_RESET_REQUEST
0x40c; while Linux runs the watchdog, bit 24 of 0x40c should be 0). Then
the next try is WDT_CLUSTER0 at 0x10050000.

Result: **#72 did not reset**: the counter ran out (wdctl `Timeleft 0`)
but DISABLE_WDT stayed 0xffffffff. Clearing bit 24 by hand (`busybox
devmem 0x16480408 32 0xfeffffff`) reset the phone at once. The vendor
driver does clear it (`s3c2410wdt_automatic_disable_wdt(wdt, false)` at
probe), so 0073 now sets `QUIRK_HAS_PMU_AUTO_DISABLE`. #73: DISABLE_WDT and
MASK both 0xfeffffff while running; `test wdt` resets after ~10 s,
`last reset was the WATCHDOG`, RST_STAT 0x01000000, S-Boot
`reset_reason=3`, probes KEPT, pmsg marker FOUND. At first no console
record survived a watchdog reset. A debug print of the zone headers at
boot (patches/debug/0076) showed the console zone intact (valid sig, old
text) but empty: nothing had been written to it. Cause: `initramfs/init`
ran `dmesg -n 1` for its bring-up report and never restored it, so in
Debian every console, ramoops included, only got emergency messages
(`reboot: Restarting system`, panics). The init now restores the level
before switch_root. #75: `/proc/sys/kernel/printk` 7, `test wdt` →
console and pmsg markers both FOUND, the console ending with the marker
written just before the reset. Layout for reference: dmesg 6 × 64 KiB at
0x92000000, console 0x92060000-0x920dffff, pmsg 0x920e0000-0x920fffff.

## 5. Forced restart (Vol Down + Power)

```sh
s8-crashlog arm forced
# hold Vol Down + Power ~10 s, then after the boot:
s8-crashlog check
```

This is a PMIC reset; DRAM may well lose its content here. Good to know
for hangs where the user forces a restart before the watchdog fires (wait
at least 40 s before forcing one from now on).

Result: not run (needs hands on the phone).

## 6. Then

- Done (2026-12-14): ramoops stays at 0x92000000, which S-Boot keeps over
  every kind of reset tested; its own logs start right after it
  (`sec_avc_log` 0x92202000, `sec_debug.base` 0x92286000). The probes are
  dropped from 0075 again (six KEPT every time, `b0000000` zeroed);
  `s8-crashlog` still handles them if a DT has `memprobe@` nodes. Tests
  2-4 without probes: run them as above and read only the marker lines.
- Run the docked overnight idle test (K2, HANDOFF-CPU.md §1 item 1). A
  freeze should now end in a reset within ~30 s, with the last console
  lines in `/var/lib/systemd/pstore/`.
