#!/bin/sh
# Run on the phone: read-only dump of the display blocks (HANDOFF-HDMI.md
# milestone M0). It reads a block only if its power domain is on and its
# clock is not gated off, because reading an unclocked block hangs the bus.
# Uses busybox devmem; nothing is written.

r() { busybox devmem $1 32; }
p() { printf '%-34s %s = %s\n' "$1" "$2" "$(r $2)"; }

# A gate register is safe to cross if it is in automatic (Q-channel) mode
# (MANUAL, bit 20, = 0) or manually on (CG_VAL, bit 21, = 1).
gate_ok() { v=$(( $(r $1) )); [ $(( v & (1<<20) )) -eq 0 ] || [ $(( v & (1<<21) )) -ne 0 ]; }
pd_on() { [ $(( $(r $1) & 0xf )) -eq 15 ]; }

echo "== PMU power domains (STATUS, 0xF = on)"
p pd_dpu0 0x16484064
p pd_dpu1 0x16484084
p "PMU+0x72C (DP PHY isolation)" 0x1648072C

echo "== CMU_DPU0 0x12800000"
for o in 0x100 0x108 0x1808 0x2000 0x2004 0x2014 0x2018 0x207c 0x3014; do
	p "cmu_dpu0+$o" $(printf 0x%x $((0x12800000 + o)))
done

echo "== DECON0 0x12860000 (panel)"
D=0x12860000
for o in 0x0 0x4 0x30 0x40 0x44 0x60 0x70 0x140 0x160 0x164 0x200 0x204 0x214 0x218; do
	p "decon0+$o" $(printf 0x%x $((D + o)))
done
for w in 0 1 2 3 4 5; do
	b=$((D + 0x1000 + w * 0x30))
	printf 'decon0 win%d  CTRL0 %s CTRL1 %s START %s END %s\n' $w \
		$(r $(printf 0x%x $b)) $(r $(printf 0x%x $((b + 4)))) \
		$(r $(printf 0x%x $((b + 8)))) $(r $(printf 0x%x $((b + 12))))
done

echo "== CMU_DPU0 gates for DPU DMA, DPP and sysmmus"
for o in 0x2034 0x2038 0x208c 0x2090 0x2094 0x2098 0x209c 0x2080 0x2084 0x2088 \
	 0x20e0 0x20e4 0x20ec 0x20f0 0x20f8 0x20fc; do
	p "cmu_dpu0+$o" $(printf 0x%x $((0x12800000 + o)))
done

echo "== DPU DMA common 0x128B0000"
if ! gate_ok 0x12802034 || ! gate_ok 0x12802038 || ! gate_ok 0x1280209c; then
	echo "DPU DMA APB/SFR clock gated: DMA not read"
else
p "dpu_dma VERSION" 0x128B0000
p "dpu_dma CH_MAP" 0x128B0004
for c in 1 2 3 4 5 6; do
	b=$((0x128B0000 + c * 0x1000))
	printf 'idma ch%d (0x%x) EN %s IN_CON %s SRC %s IMG %s BASE_Y %s\n' $c $b \
		$(r $(printf 0x%x $b)) $(r $(printf 0x%x $((b + 8)))) \
		$(r $(printf 0x%x $((b + 0x10)))) $(r $(printf 0x%x $((b + 0x18)))) \
		$(r $(printf 0x%x $((b + 0x40))))
done

fi

echo "== DPU sysmmus (CTRL CFG STATUS PT_BASE VERSION)"
for s in 0x12900000:0x128020e4 0x12910000:0x128020f0 0x12920000:0x128020fc; do
	g=${s#*:}; s=${s%:*}
	gate_ok $g || { echo "sysmmu $s: pclk gated, not read"; continue; }
	printf 'sysmmu %s %s %s %s %s %s\n' $s $(r $s) $(r $(printf 0x%x $((s + 4)))) \
		$(r $(printf 0x%x $((s + 8)))) $(r $(printf 0x%x $((s + 0xc)))) \
		$(r $(printf 0x%x $((s + 0x34))))
done

echo "== CMU_DPU1 0x12A00000 / DECON2 0x12A40000"
if pd_on 0x16484084; then
	for o in 0x0 0x100 0x120 0x140 0x1800 0x2000 0x2010 0x2014 0x2020 0x2024 0x3008 0x300c; do
		p "cmu_dpu1+$o" $(printf 0x%x $((0x12A00000 + o)))
	done
	if gate_ok 0x12A02020 && gate_ok 0x12A02010 && gate_ok 0x12A02014; then
		for o in 0x0 0x4 0x30 0x40 0x140 0x160 0x164; do
			p "decon2+$o" $(printf 0x%x $((0x12A40000 + o)))
		done
	else
		echo "DECON2 clocks gated: not read"
	fi
else
	echo "pd_dpu1 off: CMU_DPU1 and DECON2 not read"
fi

echo "== FSYS0 DP_LINK gates / DP TX 0x11090000"
p "fsys0 DP_LINK GTC" 0x1100202C
p "fsys0 DP_LINK PCLK" 0x11002030
p "fsys0 DP_LINK QCH" 0x11003008
if gate_ok 0x11002030; then
	for o in 0x0 0x4 0x8 0x100 0x104 0x608 0x900 0x904 0x9a0; do
		p "dp+$o" $(printf 0x%x $((0x11090000 + o)))
	done
else
	echo "DP_LINK PCLK gated: DP TX not read"
fi
