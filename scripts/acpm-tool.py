#!/usr/bin/env python3
"""Exynos8895 ACPM by hand through /dev/mem (research tool, run on the phone).

  acpm-tool.py regs                 MIF/INT clock registers (ECT dvfs_mif list)
  acpm-tool.py chans                ACPM channel table
  acpm-tool.py send CH W0 W1 W2 W3  one message, prints the reply
  acpm-tool.py mif-init             vendor MIF table on channel 1 (DATA_INIT)
  acpm-tool.py mif KHZ              FREQ_REQ for MIF (domain 0) on channel 0

The kernel's ACPM driver also uses channel 0 (cpufreq). It re-reads the queue
pointers from SRAM on every transfer, so a manual message works if the kernel
is not sending at the same moment: hold cpufreq still first (userspace
governor). Manual messages use sequence number 63 and only their own reply is
consumed. Layout: HANDOFF-CPU §0.2-0.4 and §0.10.
"""
import mmap, os, struct, sys, time

SRAM, SRAM_LEN = 0x16500000, 0xB400
INITDATA = 0x2850
MBOX, MBOX_INTGR0 = 0x16440000, 0x8
SEQ = 63
FREQ_REQ, DATA_INIT, SET_CONST = 0, 5, 1

# ECT MINLOCK dvfs_mif of this phone: MIF kHz -> INT minimum kHz
MIF_INT_MIN = [(1794000, 400000), (1540000, 267000), (1352000, 267000),
               (1014000, 107000), (845000, 107000), (676000, 107000),
               (546000, 107000), (421000, 107000), (286000, 107000),
               (208000, 107000)]

fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)


def mapr(base, length=0x1000):
    return mmap.mmap(fd, length, mmap.MAP_SHARED,
                     mmap.PROT_READ | mmap.PROT_WRITE, offset=base)


def rd(m, o):
    return struct.unpack_from("<I", m, o)[0]


def wr(m, o, v):
    struct.pack_into("<I", m, o, v)


def regs():
    for name, a in [("PLL_CON0_PLL_MIF", 0x16000100),
                    ("PLL_CON1_PLL_MIF", 0x16000104),
                    ("PLL_CON0_PLL_SHARED1", 0x15a80140),
                    ("MUX_CLKCMU_CORE_BUS", 0x15a81034),
                    ("DIV_CLKCMU_CORE_BUS", 0x15a81834),
                    ("MUX_CLKCMU_MIF_SWITCH", 0x15a8109c),
                    ("MIF MUX_DDRPHY2X", 0x16001000)]:
        m = mapr(a & ~0xfff)
        v = rd(m, a & 0xfff)
        extra = ""
        if name.startswith("PLL_CON0"):
            mm, p, s = (v >> 16) & 0x3ff, (v >> 8) & 0x3f, v & 7
            if p:
                extra = f"  en={v >> 31} M={mm} P={p} S={s} -> {26 * mm / (p << s):.0f} MHz"
        print(f"{name:24} {a:#x} = {v:#010x}{extra}")


def chan(sram, ch):
    """Channel descriptor. The rear/front/base fields are SRAM offsets of the
    pointer words (mainline acpm_chan_init); AP TX = APM "rx" queue."""
    o = rd(sram, INITDATA + 8) + 72 * ch
    sh = struct.unpack_from("<18I", sram, o)
    c = {"id": sh[0], "qlen": sh[13], "mlen": sh[14], "poll": sh[17],
         "tx_rear_at": sh[4], "tx_front_at": sh[5], "tx_base": sh[6],
         "rx_rear_at": sh[10], "rx_front_at": sh[11], "rx_base": sh[12]}
    for k in ("tx_rear", "tx_front", "rx_rear", "rx_front"):
        c[k] = rd(sram, c[k + "_at"])
    return c


def send(ch, words, timeout=0.2):
    sram, mbox = mapr(SRAM, SRAM_LEN), mapr(MBOX)
    c = chan(sram, ch)
    front, rear = c["tx_front"], c["tx_rear"]
    nxt = (front + 1) % c["qlen"]
    if nxt == rear:
        sys.exit(f"ch{ch}: TX queue full ({front}/{rear})")
    w = list(words) + [0] * (4 - len(words))
    w[0] = (w[0] & ~(0x3f << 16)) | (SEQ << 16)
    struct.pack_into("<4I", sram, c["tx_base"] + c["mlen"] * front, *w)
    wr(sram, c["tx_front_at"], nxt)
    wr(mbox, MBOX_INTGR0, (1 << ch) << 16)        # doorbell
    t = time.time()
    while time.time() - t < timeout:
        c = chan(sram, ch)
        r, fr = c["rx_rear"], c["rx_front"]
        if r != fr:
            msg = struct.unpack_from("<4I", sram, c["rx_base"] + c["mlen"] * r)
            if (msg[0] >> 16) & 0x3f == SEQ:
                wr(sram, c["rx_rear_at"], (r + 1) % c["qlen"])  # consume ours
                return msg
        time.sleep(0.001)
    return None


def show(tx, rx):
    print("tx", " ".join(f"{x:#010x}" for x in tx), "->",
          "no reply" if rx is None else " ".join(f"{x:#010x}" for x in rx))


cmd = sys.argv[1] if len(sys.argv) > 1 else "regs"
if cmd == "regs":
    regs()
elif cmd == "chans":
    sram = mapr(SRAM, SRAM_LEN)
    for ch in range(rd(sram, INITDATA + 0x18)):
        print(ch, chan(sram, ch))
elif cmd == "send":
    ch, *w = [int(x, 0) for x in sys.argv[2:]]
    show(w, send(ch, w))
elif cmd == "mif-init":
    for i, (f, imin) in enumerate(MIF_INT_MIN):
        w = [i, f, DATA_INIT, imin]
        show(w, send(1, w))
    w = [len(MIF_INT_MIN), 1794000, DATA_INIT, SET_CONST]
    show(w, send(1, w))
elif cmd == "mif":
    w = [0, int(sys.argv[2]), FREQ_REQ, 0]
    show(w, send(0, w, timeout=0.5))
    regs()
else:
    sys.exit(__doc__)
