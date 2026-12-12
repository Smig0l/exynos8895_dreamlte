// SPDX-License-Identifier: GPL-2.0
/*
 * dptool - Exynos8895 DisplayPort TX bring-up from userspace (/dev/mem).
 *
 * Prototype for the DP output (HANDOFF-HDMI.md §2.4, M1-M5): PHY init + PLL lock, AUX/DPCD,
 * EDID over I2C-over-AUX, link training, DP BIST colour bars. Sequences follow
 * the vendor driver (vendor-kernel/drivers/video/fbdev/exynos/dpu/
 * displayport_reg.c / displayport_drv.c). Needs the USB-C hub in DP alt mode
 * (s2mm005 "DP Configure"), so the DP lanes are already released by the USB
 * PHY.
 *
 *   dptool status                 read-only register dump
 *   dptool init                   AUX switch, isolation off, TX/PHY init
 *   dptool dpcd                   init + DPCD caps + sink status
 *   dptool edid                   init + EDID (hex)
 *   dptool train  [rate] [lanes]  init + link training (rate 6/a/14)
 *   dptool bist   [secs] [mode]   init + train + colour bars, hold secs
 *   dptool off                    video off, PHY off, isolation on
 *
 * Options via env: DP_SWSEL=0|1 (default: from gpi1-7), DP_LANES=1|2|4,
 * DP_RATE=6|a|14, DP_HPD=1 (force HPD in the TX).
 */
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <linux/gpio.h>

#define DP_BASE		0x11090000UL
#define PMU_BASE	0x16480000UL
#define CMU_DPU1_BASE	0x12A00000UL
#define PMU_DP_PHY_ISO	0x72C

/* DP TX registers (vendor regs-displayport.h) */
#define Function_En_1		0x18
#define Function_En_2		0x1C
#define Function_En_4		0x24
#define SW_Reset		0x100
#define Lane_Map		0x35C
#define Common_Interrupt_Status_2 0x3C8
#define Common_Interrupt_Status_4 0x3D0
#define DP_Interrupt_Status	0x3DC
#define Common_Interrupt_Mask_4	0x3EC
#define DP_Interrupt_Status_Mask_1 0x3F8
#define DP_System_Control_HPD	0x608
#define DP_Main_Link_Bandwidth_Setting 0x680
#define DP_Main_Link_Lane_Count	0x684
#define DP_Training_Pattern_Set	0x688
#define DP_Lane_0_Link_Training_Control 0x68C
#define DP_Debug_1		0x6C0
#define Phy_Enable		0x900
#define Phy_Resetn		0x904
#define Phy_LN0_Lane_Ctl	0x940
#define Phy_Lock_Mon		0x950
#define Phy_Lane_SFR_Ctl_Mode	0x980
#define PHY_Link_Clock_Selection 0x9A0
#define Video_Control_1		0x1020
#define Video_Control_2		0x1024
#define Video_Control_4		0x102C
#define Video_Control_10	0x1044
#define Total_Line_Low_Byte	0x1048
#define DP_System_Control_3	0x1608
#define DP_System_Control_4	0x160C
#define AUX_Ch_MISC_Ctrl_1	0x3004
#define AUX_Ch_Defer_Ctrl	0x3010
#define Req_Addr_0		0x3030
#define Req_Op_En		0x3040
#define AUX_Status_0		0x3044
#define AUX_Status_1		0x3048
#define AUX_Status_2		0x304C
#define AUX_Status_3		0x3050
#define Read_Error_Ctrl		0x3054
#define SEND_DATA		0x3100
#define RECEIVED_DATA		0x3200

#define CMN_PHY_RSTN	(1 << 5)
#define CMN_INIT_RSTN	(1 << 4)
#define LN0 (1 << 3)
#define LN1 (1 << 2)
#define LN2 (1 << 1)
#define LN3 (1 << 0)

#define I2C_WRITE	0x4
#define I2C_READ	0x5
#define DPCD_WRITE	0x8
#define DPCD_READ	0x9

/* CMU_DPU1 */
#define PLL_CON0_PLL_DPU	0x140
#define DIV_DECON2		0x1800

static volatile uint32_t *dp, *pmu, *cmu;
static int swsel = -1;	/* vendor dp_sw_sel = gpi1-7 (plug A = 1) */
static int max_lanes = 2;	/* pin D */
static int verbose;

static uint32_t rd(uint32_t o) { return dp[o / 4]; }
static void wr(uint32_t o, uint32_t v) { dp[o / 4] = v; }
static void wrm(uint32_t o, uint32_t v, uint32_t m) { wr(o, (rd(o) & ~m) | (v & m)); }

static void udelay(long us)
{
	struct timespec ts = { us / 1000000, (us % 1000000) * 1000 };
	nanosleep(&ts, NULL);
}

static void *map(unsigned long base, size_t len)
{
	static int fd = -1;
	void *p;

	if (fd < 0)
		fd = open("/dev/mem", O_RDWR | O_SYNC);
	if (fd < 0) {
		perror("/dev/mem");
		exit(1);
	}
	p = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, base);
	if (p == MAP_FAILED) {
		perror("mmap");
		exit(1);
	}
	return p;
}

/* ---- GPIO (character device) ---- */

static int gpio_chip(const char *label)
{
	glob_t g;
	int fd = -1;

	glob("/dev/gpiochip*", 0, NULL, &g);
	for (size_t i = 0; i < g.gl_pathc; i++) {
		struct gpiochip_info info;
		int f = open(g.gl_pathv[i], O_RDWR);

		if (f < 0)
			continue;
		if (!ioctl(f, GPIO_GET_CHIPINFO_IOCTL, &info) && !strcmp(info.label, label)) {
			fd = f;
			break;
		}
		close(f);
	}
	globfree(&g);
	return fd;
}

/* returns the line fd; keeps the request while the process lives */
static int gpio_req(const char *chip, int line, int out, int val)
{
	struct gpio_v2_line_request req;
	int cfd = gpio_chip(chip);

	if (cfd < 0) {
		fprintf(stderr, "gpio chip %s not found\n", chip);
		return -1;
	}
	memset(&req, 0, sizeof(req));
	req.offsets[0] = line;
	req.num_lines = 1;
	strcpy(req.consumer, "dptool");
	req.config.flags = out ? GPIO_V2_LINE_FLAG_OUTPUT : GPIO_V2_LINE_FLAG_INPUT;
	if (out) {
		req.config.num_attrs = 1;
		req.config.attrs[0].attr.id = GPIO_V2_LINE_ATTR_ID_OUTPUT_VALUES;
		req.config.attrs[0].attr.values = val ? 1 : 0;
		req.config.attrs[0].mask = 1;
	}
	if (ioctl(cfd, GPIO_V2_GET_LINE_IOCTL, &req) < 0) {
		fprintf(stderr, "gpio %s-%d: %s\n", chip, line, strerror(errno));
		close(cfd);
		return -1;
	}
	close(cfd);
	return req.fd;
}

static int gpio_get(int fd)
{
	struct gpio_v2_line_values v = { .mask = 1 };

	if (ioctl(fd, GPIO_V2_LINE_GET_VALUES_IOCTL, &v) < 0)
		return -1;
	return v.bits & 1;
}

static int aux_sw_oe_fd = -1, sbu_sel_fd = -1;

static void aux_switch_on(void)
{
	if (swsel < 0) {
		int fd = gpio_req("gpi1", 7, 0, 0);

		swsel = fd >= 0 ? gpio_get(fd) : 1;
		if (fd >= 0)
			close(fd);
		printf("gpi1-7 (usb_con_sel) = %d -> dp_sw_sel %d (%s)\n", swsel, swsel,
		       swsel ? "plug A / CC1" : "plug B / CC2");
	}
	/* vendor displayport_aux_sel(): sbu_sw_sel = !dp_sw_sel */
	int sbu = getenv("DP_SBU") ? atoi(getenv("DP_SBU")) : !swsel;
	int oe = getenv("DP_OE") ? atoi(getenv("DP_OE")) : 0;

	sbu_sel_fd = gpio_req("gpe7", 5, 1, sbu);
	/* vendor displayport_aux_onoff(1): aux_sw_oe active low */
	aux_sw_oe_fd = gpio_req("gpi1", 3, 1, oe);
	printf("AUX switch: gpe7-5 = %d, gpi1-3 = %d (%s)\n", sbu, oe,
	       sbu_sel_fd >= 0 && aux_sw_oe_fd >= 0 ? "ok" : "FAILED");
}

/* ---- DP TX init (vendor displayport_reg_init) ---- */

static uint32_t lane_bits(void)
{
	if (max_lanes == 4)
		return LN0 | LN1 | LN2 | LN3;
	return swsel ? (LN0 | LN1) : (LN2 | LN3);
}

static void phy_init_settings(void)
{
	static const uint32_t cmn[4][10] = {
		/* RBR_9..RBR_0 @0x800 */
		{ 0x00000000, 0x01918888, 0x88063202, 0x00C48829, 0xBAC00080,
		  0xC00044F6, 0x25852400, 0x20653372, 0x88448720, 0x5B113E41 },
		/* HBR @0x840 */
		{ 0x0, 0x01918888, 0x88061F62, 0x00C48829, 0xBAC00080,
		  0xC00044F6, 0x25852400, 0x20653372, 0x88448810, 0x681468C1 },
		/* HBR2 @0x86C */
		{ 0x0, 0x01918888, 0x88061F62, 0x00C48829, 0xBAC00080,
		  0xC00044F6, 0x25852400, 0x20653372, 0x88448810, 0x680468C1 },
		/* Cmn_Ctl @0x910 */
		{ 0x0, 0x01918888, 0x88060002, 0x00C48829, 0xBAC00080,
		  0xC00044F6, 0x25852400, 0x20653372, 0x88448810, 0x680468C1 },
	};
	static const uint32_t base[4] = { 0x800, 0x840, 0x86C, 0x910 };

	for (int t = 0; t < 4; t++)
		for (int i = 0; i < 10; i++)
			wr(base[t] + i * 4, cmn[t][i]);
	for (int l = 0; l < 4; l++)
		wr(Phy_LN0_Lane_Ctl + l * 4, 0x01040008);
	wr(0x984, 0x05AD05AD);	/* Phy_Lane01_Emphasis */
	wr(0x988, 0x05AD05AD);	/* Phy_Lane23_Emphasis */
	for (int l = 0; l < 4; l++)
		wr(0x98C + l * 4, 0x05030100);	/* LNx amplitude */
	/* CMN_CTL_SFR_CTL_MODE | LNx_EMP/AMP_SFR_CTL_MODE */
	wrm(Phy_Lane_SFR_Ctl_Mode, 0x1FF, 0x1FF);
}

static int wait_bits(uint32_t reg, uint32_t mask, uint32_t want, int us)
{
	for (int i = 0; i < us; i += 10) {
		if ((rd(reg) & mask) == want)
			return 0;
		udelay(10);
	}
	return -1;
}

static int dp_init(void)
{
	uint32_t v;

	aux_switch_on();

	/* phy_power_on(): PMU DP PHY isolation bypass */
	pmu[PMU_DP_PHY_ISO / 4] |= 1;
	printf("PMU+0x72C = 0x%x\n", pmu[PMU_DP_PHY_ISO / 4]);

	wrm(SW_Reset, 1, 1);
	if (wait_bits(SW_Reset, 1, 0, 1000))
		printf("SW reset timeout\n");

	phy_init_settings();
	/* reset leaves PHY_CLK_BW_SET = 3; start at HBR */
	wr(DP_Main_Link_Bandwidth_Setting, 0x0A);
	wrm(Phy_Lane_SFR_Ctl_Mode, 1 << 12, 3 << 12);
	if (getenv("DP_AUXINV"))
		wrm(0x3000, atoi(getenv("DP_AUXINV")) ? 1 << 7 : 0, 1 << 7);
	wr(Phy_Enable, 0xF0 | lane_bits());	/* AUX, BGR, BIAS, PLL + lanes */
	udelay(110);
	wrm(Phy_Resetn, CMN_INIT_RSTN, CMN_INIT_RSTN);
	udelay(22);
	wrm(Phy_Resetn, CMN_PHY_RSTN, CMN_PHY_RSTN);
	if (wait_bits(Phy_Lock_Mon, 1, 1, 2000))
		printf("PHY PLL lock TIMEOUT (Phy_Lock_Mon 0x%x)\n", rd(Phy_Lock_Mon));
	else
		printf("PHY PLL locked (Phy_Lock_Mon 0x%x)\n", rd(Phy_Lock_Mon));
	udelay(165);
	wrm(Phy_Resetn, lane_bits(), lane_bits());

	wr(Function_En_1, 0x9C);
	wr(Function_En_2, 0xF8);
	wr(Function_En_4, 0x01);

	/* interrupts off (polling) */
	wr(DP_Interrupt_Status, ~0u);
	wr(Common_Interrupt_Status_2, ~0u);
	wr(Common_Interrupt_Status_4, ~0u);
	wrm(Common_Interrupt_Mask_4, 0, 0x7);
	wrm(DP_Interrupt_Status_Mask_1, 0, 1 << 6);

	/* lane map (pin C/D/E/F) */
	if (swsel)
		v = 3 << 6 | 2 << 4 | 1 << 2 | 0;
	else
		v = 0 << 6 | 1 << 4 | 2 << 2 | 3;
	wr(Lane_Map, v);

	if (getenv("DP_HPD") && atoi(getenv("DP_HPD")))
		wrm(DP_System_Control_HPD, 0x30, 0x30);	/* F_HPD | HPD_CTRL */

	printf("init: Phy_Enable 0x%x Phy_Resetn 0x%x Lane_Map 0x%x HPD 0x%x\n",
	       rd(Phy_Enable), rd(Phy_Resetn), rd(Lane_Map), rd(DP_System_Control_HPD));
	return 0;
}

/* ---- AUX ---- */

static int aux_xfer(int cmd, uint32_t addr, int len, uint8_t *buf, int addr_only)
{
	uint32_t s0, s1;
	int ret = -1;

	for (int retry = 0; retry < 3; retry++) {
		wrm(Req_Op_En, 1 << 7, 1 << 7);		/* BUF_CLR */
		wrm(Read_Error_Ctrl, 1, 1);		/* ERROR_CLR */
		wrm(AUX_Ch_Defer_Ctrl, 1 << 7, 1 << 7);
		wrm(AUX_Ch_MISC_Ctrl_1, 3 << 6, 3 << 6);	/* 1800 us */
		wrm(Req_Op_En, addr_only ? 1 << 6 : 0, 1 << 6);
		wr(Req_Addr_0, ((len ? len - 1 : 0) & 0x3F) << 24 | (cmd & 0xF) << 20 |
		   (addr & 0xFFFFF));
		if (!(cmd & 1) && !addr_only)
			for (int i = 0; i < len; i++)
				wrm(SEND_DATA + (i / 4) * 4, (uint32_t)buf[i] << ((i % 4) * 8),
				    0xFFu << ((i % 4) * 8));
		wrm(Req_Op_En, 1 << 4, 1 << 4);		/* AUX_OP_EN */
		if (wait_bits(Req_Op_En, 1 << 4, 0, 50000)) {
			printf("  AUX op timeout\n");
			ret = -2;
			continue;
		}
		s0 = rd(AUX_Status_0);
		s1 = rd(AUX_Status_1);
		if ((s0 & 0xF) || s1) {
			if (verbose)
				printf("  AUX cmd %x addr %x: stat0 0x%x stat1 0x%x stat2 0x%x stat3 0x%x err 0x%x\n",
				       cmd, addr, s0, s1, rd(AUX_Status_2), rd(AUX_Status_3),
				       rd(Read_Error_Ctrl));
			ret = -3;
			udelay(400);
			continue;
		}
		if ((cmd & 1) && !addr_only)
			for (int i = 0; i < len; i++)
				buf[i] = rd(RECEIVED_DATA + (i / 4) * 4) >> ((i % 4) * 8);
		ret = 0;
		break;
	}
	if (addr_only)
		wrm(Req_Op_En, 0, 1 << 6);
	return ret;
}

static int dpcd_read(uint32_t addr, int len, uint8_t *buf)
{
	for (int i = 0; i < len; i += 16) {
		int n = len - i > 16 ? 16 : len - i;
		int r = aux_xfer(DPCD_READ, addr + i, n, buf + i, 0);

		if (r)
			return r;
	}
	return 0;
}

static int dpcd_write(uint32_t addr, int len, uint8_t *buf)
{
	return aux_xfer(DPCD_WRITE, addr, len, buf, 0);
}

static int dpcd_wb(uint32_t addr, uint8_t v)
{
	return dpcd_write(addr, 1, &v);
}

static void hexdump(const char *t, uint32_t addr, const uint8_t *b, int n)
{
	for (int i = 0; i < n; i += 16) {
		printf("%s %05x:", t, addr + i);
		for (int j = i; j < i + 16 && j < n; j++)
			printf(" %02x", b[j]);
		printf("\n");
	}
}

static uint8_t caps[16];

static int read_caps(void)
{
	int r = dpcd_read(0x0, 16, caps);

	if (r) {
		printf("DPCD read failed (%d): no AUX reply\n", r);
		return r;
	}
	hexdump("DPCD", 0, caps, 16);
	printf("DPCD rev %d.%d, max rate 0x%02x, max lanes %d%s%s, downstream port %s type %d\n",
	       caps[0] >> 4, caps[0] & 0xF, caps[1], caps[2] & 0x1F,
	       caps[2] & 0x80 ? ", enhanced framing" : "", caps[2] & 0x40 ? ", TPS3" : "",
	       caps[5] & 1 ? "present" : "absent", (caps[5] >> 1) & 3);
	return 0;
}

static int cmd_dpcd(void)
{
	uint8_t b[16];

	verbose = 1;
	if (read_caps())
		return 1;
	if (!dpcd_read(0x200, 8, b))
		hexdump("STAT", 0x200, b, 8);
	if (!dpcd_read(0x80, 16, b))
		hexdump("DSPT", 0x80, b, 16);
	if (!dpcd_read(0x500, 16, b))
		hexdump("SINK", 0x500, b, 16);
	if (!dpcd_read(0x600, 1, b))
		printf("SET_POWER 0x600 = 0x%02x\n", b[0]);
	return 0;
}

/* ---- EDID (vendor displayport_reg_edid_read) ---- */

static int edid_block(int blk, uint8_t *data)
{
	uint8_t off = blk * 128;
	int r;

	aux_xfer(I2C_WRITE, 0x50, 0, NULL, 1);
	r = aux_xfer(I2C_WRITE, 0x50, 1, &off, 0);
	if (r)
		return r;
	for (int i = 0; i < 128; i += 16) {
		r = aux_xfer(I2C_READ, 0x50, 16, data + i, 0);
		if (r)
			return r;
	}
	aux_xfer(I2C_WRITE, 0x50, 0, NULL, 1);
	return 0;
}

static int cmd_edid(void)
{
	uint8_t e[256];
	int r, n;

	verbose = 1;
	r = edid_block(0, e);
	if (r) {
		printf("EDID read failed (%d)\n", r);
		return 1;
	}
	n = 1 + (e[126] ? 1 : 0);
	if (n > 1 && edid_block(1, e + 128))
		n = 1;
	for (int i = 0; i < n * 128; i += 16) {
		for (int j = 0; j < 16; j++)
			printf("%02x", e[i + j]);
		printf("\n");
	}
	printf("EDID: manufacturer %c%c%c product %04x, %d block(s)\n",
	       ((e[8] >> 2) & 0x1F) + '@', (((e[8] & 3) << 3) | (e[9] >> 5)) + '@',
	       (e[9] & 0x1F) + '@', e[10] | e[11] << 8, n);
	/* preferred timing */
	{
		uint8_t *d = e + 54;
		int pc = (d[0] | d[1] << 8) * 10;
		int ha = d[2] | (d[4] & 0xF0) << 4, hb = d[3] | (d[4] & 0xF) << 8;
		int va = d[5] | (d[7] & 0xF0) << 4, vb = d[6] | (d[7] & 0xF) << 8;

		if (pc)
			printf("preferred: %dx%d, pixel clock %d kHz, htotal %d vtotal %d, %.2f Hz\n",
			       ha, va, pc, ha + hb, va + vb,
			       pc * 1000.0 / ((ha + hb) * (va + vb)));
	}
	return 0;
}

/* ---- link training (vendor displayport_full_link_training) ---- */

static const uint32_t phy_lane_param[4][4] = {
	{ 0x01040508, 0x03045408, 0x0104A008, 0x0104A008 },
	{ 0x03040408, 0x01046008, 0x0304A008, 0x0304A008 },
	{ 0x03242108, 0x03247008, 0x0304A008, 0x0304A008 },
	{ 0x03040008, 0x03045008, 0x0304A008, 0x0304A008 },
};

static void set_vs_pe(const uint8_t *v, const uint8_t *p)
{
	for (int i = 0; i < 4; i++)
		wr(DP_Lane_0_Link_Training_Control + i * 4, v[i] | p[i] << 3);
	/* pin C/D/E/F mapping of logical lane -> PHY LN */
	for (int ln = 0; ln < 4; ln++) {
		int l = swsel ? ln : 3 - ln;

		wr(Phy_LN0_Lane_Ctl + ln * 4, phy_lane_param[v[l]][p[l]]);
	}
}

static int link_rate = 0x0A, lanes;

static int cmd_train(void)
{
	uint8_t v[4] = { 0 }, p[4] = { 0 }, b[8], set[4];
	int interval, tries, same, last_v0 = -1;
	uint32_t ok_mask;

	if (read_caps())
		return 1;
	lanes = caps[2] & 0x1F;
	if (lanes > max_lanes)
		lanes = max_lanes;
	if (getenv("DP_RATE"))
		link_rate = strtol(getenv("DP_RATE"), NULL, 16);
	if (link_rate > caps[1])
		link_rate = caps[1];
	interval = caps[0xE] & 0x7F;
	printf("training: rate 0x%02x, %d lanes, aux rd interval %d\n", link_rate, lanes, interval);

	wrm(Phy_Resetn, 0, CMN_PHY_RSTN);
	wr(DP_Main_Link_Bandwidth_Setting, link_rate);
	wrm(Phy_Lane_SFR_Ctl_Mode,
	    (link_rate == 0x14 ? 2 : link_rate == 0x0A ? 1 : 0) << 12, 3 << 12);
	wr(DP_Main_Link_Lane_Count, lanes);
	wrm(Phy_Resetn, CMN_PHY_RSTN, CMN_PHY_RSTN);
	if (caps[2] & 0x80)
		wrm(DP_System_Control_4, 1 << 3, 1 << 3);

	b[0] = link_rate;
	b[1] = lanes | (caps[2] & 0x80);
	dpcd_write(0x100, 2, b);
	if (wait_bits(Phy_Lock_Mon, 1, 1, 2000))
		printf("PHY PLL lock timeout after rate change\n");

	/* clock recovery */
	wrm(DP_Training_Pattern_Set, 0, 7 << 2);
	wrm(DP_Training_Pattern_Set, 1, 3);
	wrm(DP_Training_Pattern_Set, 1 << 5, 1 << 5);
	dpcd_wb(0x102, 0x21);
	ok_mask = lanes == 4 ? 0xF : lanes == 2 ? 0x3 : 0x1;

	for (tries = 0, same = 0; tries < 32; tries++) {
		uint32_t cr = 0;

		set_vs_pe(v, p);
		for (int i = 0; i < 4; i++)
			set[i] = v[i] | p[i] << 3 | (v[i] == 3 ? 4 : 0) | (p[i] == 3 ? 0x20 : 0);
		dpcd_write(0x103, lanes, set);
		udelay(interval ? interval * 4000 + 400 : 400);
		if (dpcd_read(0x202, 6, b)) {
			printf("CR: status read failed\n");
			return 1;
		}
		for (int l = 0; l < 4; l++)
			if ((b[l / 2] >> ((l & 1) * 4)) & 1)
				cr |= 1 << l;
		printf("CR try %d: vs %d%d pe %d%d lane status %02x %02x adj %02x %02x -> cr 0x%x\n",
		       tries, v[0], v[1], p[0], p[1], b[0], b[1], b[4], b[5], cr);
		if ((cr & ok_mask) == ok_mask)
			break;
		for (int l = 0; l < 4; l++) {
			int a = b[4 + l / 2] >> ((l & 1) * 4);

			v[l] = a & 3;
			p[l] = (a >> 2) & 3;
		}
		same = v[0] == last_v0 ? same + 1 : 0;
		last_v0 = v[0];
		if (same >= 5 || (v[0] == 3 && same >= 1)) {
			printf("CR failed\n");
			goto fail;
		}
	}
	if (tries == 32)
		goto fail;

	/* channel equalization */
	{
		int tps3 = caps[2] & 0x40;

		wrm(DP_Training_Pattern_Set, tps3 ? 3 : 2, 3);
		dpcd_wb(0x102, tps3 ? 0x23 : 0x22);
	}
	for (tries = 0; tries < 6; tries++) {
		uint32_t eq = 0, sl = 0, cr = 0;

		set_vs_pe(v, p);
		for (int i = 0; i < 4; i++)
			set[i] = v[i] | p[i] << 3 | (v[i] == 3 ? 4 : 0) | (p[i] == 3 ? 0x20 : 0);
		dpcd_write(0x103, lanes, set);
		udelay(interval ? interval * 4000 : 400);
		if (dpcd_read(0x202, 6, b))
			goto fail;
		for (int l = 0; l < 4; l++) {
			int s = b[l / 2] >> ((l & 1) * 4);

			cr |= (s & 1) << l;
			eq |= ((s >> 1) & 1) << l;
			sl |= ((s >> 2) & 1) << l;
		}
		printf("EQ try %d: vs %d%d pe %d%d status %02x %02x align %02x -> cr %x eq %x lock %x\n",
		       tries, v[0], v[1], p[0], p[1], b[0], b[1], b[2], cr, eq, sl);
		if ((cr & ok_mask) != ok_mask) {
			printf("EQ: lost CR\n");
			goto fail;
		}
		if ((eq & ok_mask) == ok_mask && (sl & ok_mask) == ok_mask && (b[2] & 1)) {
			wrm(DP_Training_Pattern_Set, 0, 3);
			wrm(DP_Training_Pattern_Set, 0, 1 << 5);
			dpcd_wb(0x102, 0);
			printf("LINK TRAINED: rate 0x%02x x %d lanes, vs %d pe %d\n",
			       link_rate, lanes, v[0], p[0]);
			return 0;
		}
		for (int l = 0; l < 4; l++) {
			int a = b[4 + l / 2] >> ((l & 1) * 4);

			v[l] = a & 3;
			p[l] = (a >> 2) & 3;
		}
	}
fail:
	wrm(DP_Training_Pattern_Set, 0, 3);
	dpcd_wb(0x102, 0);
	printf("link training FAILED\n");
	return 1;
}

/* ---- video: pixel clock + BIST ---- */

struct mode {
	const char *name;
	int htot, hact, vfp, vsw, vbp, vtot, vact, hfp, hsw, hbp;
	int p, m, s, div;	/* PLL_DPU P/M/S + DECON2 divider */
	int vneg, hneg;
};

static const struct mode modes[] = {
	{ "1080p60", 2200, 1920, 4, 5, 36, 1125, 1080, 88, 44, 148, 0x0D, 0x252, 3, 1, 0, 0 },
	{ "720p60", 1650, 1280, 5, 5, 20, 750, 720, 110, 40, 220, 0x0D, 0x252, 4, 1, 0, 0 },
	{ "480p60", 800, 640, 10, 2, 33, 525, 480, 16, 96, 48, 0x0D, 0x1F8, 3, 5, 1, 1 },
};

static void set_pixel_clock(const struct mode *m)
{
	uint32_t v;

	cmu[DIV_DECON2 / 4] = (cmu[DIV_DECON2 / 4] & ~7u) | (m->div - 1);
	v = cmu[PLL_CON0_PLL_DPU / 4];
	v &= ~((0x3FFu << 16) | (0x3Fu << 8) | 7u);
	v |= (uint32_t)m->m << 16 | m->p << 8 | m->s;
	cmu[PLL_CON0_PLL_DPU / 4] = v;
	cmu[PLL_CON0_PLL_DPU / 4] = v | 1u << 31 | 1u << 28;
	for (int i = 0; i < 100 && !(cmu[PLL_CON0_PLL_DPU / 4] & (1u << 29)); i++)
		udelay(10);
	cmu[PLL_CON0_PLL_DPU / 4] |= 1 << 4;	/* MUX_SEL: PLL output */
	printf("PLL_DPU 0x%08x (lock bit29 %d), DIV_DECON2 0x%x\n",
	       cmu[PLL_CON0_PLL_DPU / 4], !!(cmu[PLL_CON0_PLL_DPU / 4] & (1u << 29)),
	       cmu[DIV_DECON2 / 4]);
}

static void bist_start(const struct mode *m, int type)
{
	const int t[] = { m->vtot, m->vact, m->vfp, m->vsw, m->vbp, m->htot, m->hact,
			  m->hfp, m->hsw, m->hbp };
	uint32_t o = Total_Line_Low_Byte;

	set_pixel_clock(m);
	wrm(Video_Control_2, 0, 1 << 7);		/* VESA range */
	wrm(Video_Control_2, 1 << 4, 7 << 4);		/* 8 bpc */
	wrm(Video_Control_2, 0, 3);			/* RGB */
	wrm(Video_Control_10, 0, 1 << 4);		/* F_SEL */
	/* total/active line: 2 bytes, vfp/vsw/vbp: 1 byte, then 5 x 2 bytes */
	for (int i = 0; i < 10; i++) {
		if (i >= 2 && i <= 4) {
			wr(o, t[i] & 0xFF);
			o += 4;
		} else {
			wr(o, t[i] & 0xFF);
			wr(o + 4, (t[i] >> 8) & 0xFF);
			o += 8;
		}
	}
	wrm(Video_Control_10, m->vneg << 1 | m->hneg, 3);
	wrm(DP_System_Control_4, 0, 1 << 2);		/* M_VID auto */
	wrm(Video_Control_4, type, 3);			/* BIST type */
	wrm(DP_System_Control_3, 3, 3);			/* F_VALID | VALID_CTRL */
	wrm(Video_Control_4, 1 << 3, 1 << 3);		/* BIST_EN */
	wrm(Video_Control_1, 1 << 7, 1 << 7);		/* VIDEO_EN */
	printf("BIST %s type %d on: Video_Control_1 0x%x _4 0x%x, timing regs 0x1048..0x1088 written (last 0x%x)\n",
	       m->name, type, rd(Video_Control_1), rd(Video_Control_4), o);
}

/* ---- M6: DECON2 + DPP G1 scanout (vendor decon_reg_init/start, dpp_reg_init) ---- */

#define DECON0_BASE	0x12860000UL
#define DECON2_BASE	0x12A40000UL
#define IDMA_G1_BASE	0x128B2000UL
#define DPP_G1_BASE	0x12852000UL
#define IDMA_G0_BASE	0x128B1000UL
#define DP_WIN		0	/* DECON2 window; registers live in DECON0's window block */
#define G1_CH		3	/* dpu_dma_type_to_channel(IDMA_G1) */

static volatile uint32_t *d0, *d2, *g1, *dpp1, *g0;

#define D2(o)	d2[(o) / 4]
#define D0(o)	d0[(o) / 4]
#define G1(o)	g1[(o) / 4]
#define DPP1(o)	dpp1[(o) / 4]

static void d2m(uint32_t o, uint32_t v, uint32_t m) { D2(o) = (D2(o) & ~m) | (v & m); }

static void decon2_stop(void)
{
	if (!(D2(0x0) & (1 << 4)))
		return;
	d2m(0x0, 0, 3);				/* DECON_EN | DECON_EN_F off */
	d2m(0x60, 1u << 31, 1u << 31);
	for (int i = 0; i < 100 && (D2(0x0) & (1 << 4)); i++)
		udelay(1000);
	printf("DECON2 stopped (GLOBAL_CONTROL 0x%x)\n", D2(0x0));
}

static void decon2_init(const struct mode *m)
{
	int w = m->hact, h = m->vact;

	/* DPU1 bus clocks: user muxes from OSCCLK to CMU_DPU0's CLKCMU_DPU1_BUSD/P */
	cmu[0x100 / 4] |= 1 << 4;
	cmu[0x120 / 4] |= 1 << 4;

	decon2_stop();
	/* sync polarity is written inverted (vendor decon_enable) */
	d2m(0x140, (m->vneg ? 0 : 1) << 2 | (m->hneg ? 0 : 1) << 1, 3 << 1);
	d2m(0xF0, ~0u, 0x00511000);		/* CLOCK_CONTROL_0_T_MASK */
	D2(0x30) = 1 << 16 | 1 << 20;		/* SRAM_SHARE: FF1 | FF2 (DECON0 has FLOATING | FF0) */
	d2m(0x0, 0, 1 << 8);			/* RGB IF (video mode) */
	d2m(0x200, h << 16 | w, 0x3FFF3FFF);	/* blender BG size */
	D2(0x204) = w * h;
	d2m(0x70, 1, 1);			/* HW_TRIG_EN */
	/* interrupts: DISPIF FIFO, underrun, frame done, vsync status */
	D2(0x4C) = ~0u;
	D2(0x50) = ~0u;
	d2m(0x40, 2 << 9 | 1 << 8 | 1 << 13 | 1 << 16 | 1 << 17 | 1 << 4 | 1, 0x00073711);
	D2(0x44) = 1 << 8 | 1 << 4 | 1;
	d2m(0x140, 3 << 12, 3 << 12);		/* underrun: VCLK not affected */
	d2m(0x140, 1 << 4, 1 << 4);		/* VCLK free run */
	d2m(0x140, 0, 7 << 8);			/* RGB order */
	D2(0x150) = m->vbp << 16 | m->vfp;
	D2(0x154) = m->vsw;
	D2(0x158) = m->hbp << 16 | m->hfp;
	D2(0x15C) = m->hsw;
	d2m(0x230, 0x008, 0x7 << 12 | 0x1FF);	/* DECON2_NOCOMP_FF0_FORMATTER0_DISPIF */
	D2(0x120) = h << 16 | w;		/* frame FIFO 0 */
	D2(0x124) = w * h;
	d2m(0x130, w, 0xFFFF);
	D2(0x1A0) = h << 16 | w;		/* formatter 0 */
	D2(0x1A4) = w * h;
	D2(0x160) = h << 16 | w;		/* DISPIF size */
	D2(0x164) = w * h;
	d2m(0x0, 0, 1);				/* per-frame off */
	D2(0x4C) = ~0u;
	D2(0x50) = ~0u;
	printf("DECON2 init %dx%d: CTRL 0x%x DISPIF 0x%x PATH2 0x%x TRIG 0x%x\n", w, h,
	       D2(0x0), D2(0x140), D2(0x230), D2(0x70));
}

/* plane: src buffer (addr, full width fw x fh, crop at sx,sy size pw x ph) at (x,y) */
static void g1_plane(uint32_t addr, int fw, int fh, int sx, int sy, int pw, int ph, int x, int y)
{
	uint32_t wc0 = 0x1000 + DP_WIN * 0x30;

	/* IDMA G1 (vendor dpp_reg_init + configure_params; values as S-Boot's G0) */
	G1(0x04) = 1;				/* IRQ enable, nothing masked */
	G1(0x08) = 0x40 << 19 | 4 << 11;	/* IC_MAX 64, XRGB8888, no flip/AFBC/block */
	G1(0x0C) = 0xFFu << 24;			/* frame alpha */
	G1(0x10) = fh << 16 | fw;
	G1(0x14) = sy << 16 | sx;
	G1(0x18) = ph << 16 | pw;
	G1(0x34) = 0x44444444;
	G1(0x38) = 0x44444444;
	G1(0x40) = addr;
	G1(0x44) = 0;
	G1(0x58) = 0xFF;			/* dynamic gating */
	G1(0x5C) &= ~1u;			/* HW recovery off */
	DPP1(0x04) = 1;
	DPP1(0x08) = 0;				/* RGB, per-frame alpha */
	DPP1(0x18) = ph << 16 | pw;
	G1(0x00) |= 1 << 4;			/* IDMA_SFR_UPDATE_FORCE */
	DPP1(0x00) |= 1 << 4;			/* DPP_SFR_UPDATE_FORCE */

	/* window (DECON0 block, as vendor decon_reg_set_window_control(0, ...)) */
	D0(wc0 + 0x00) = 0x102;			/* PD_FUNC_COPY, alpha mult AF (as S-Boot win5) */
	D0(wc0 + 0x04) = 0;
	D0(wc0 + 0x08) = y << 16 | x;
	D0(wc0 + 0x0C) = (y + ph - 1) << 16 | (x + pw - 1);
	D0(wc0 + 0x18) = 0;
	D0(wc0 + 0x1C) = pw * ph;
	d2m(0x214, 1 << (4 * DP_WIN), 3 << (4 * DP_WIN));		/* WIN_EN, no map colour */
	d2m(0x218, G1_CH << (4 * DP_WIN), 7 << (4 * DP_WIN));		/* channel map */
	printf("G1: base 0x%08x src %dx%d @%d,%d -> win%d %dx%d @%d,%d; IDMA IRQ 0x%x\n", addr,
	       fw, fh, sx, sy, DP_WIN, pw, ph, x, y, G1(0x04));
}

static int decon2_start(void)
{
	d2m(0x0, 3, 3);				/* DECON_EN | DECON_EN_F */
	d2m(0x60, 1u << 31 | 0x1F, 1u << 31 | 0x1F);
	for (int i = 0; i < 20; i++) {
		if (D2(0x0) & (1 << 4)) {
			printf("DECON2 running (GLOBAL_CONTROL 0x%x)\n", D2(0x0));
			return 0;
		}
		udelay(1000);
	}
	printf("DECON2 did NOT start (GLOBAL_CONTROL 0x%x)\n", D2(0x0));
	return 1;
}

static void decon2_status(void)
{
	printf("DECON2: CTRL 0x%x IRQ_PEND 0x%x EXTRA_PEND 0x%x SHADOW 0x%x FF0 level 0x%x RSC 0x%x/0x%x/0x%x\n",
	       D2(0x0), D2(0x4C), D2(0x50), D2(0x60), D2(0x134), D2(0x10), D2(0x14), D2(0x18));
	printf("G1: ENABLE 0x%x IRQ 0x%x CFG_ERR 0x%x  DPP IRQ 0x%x  DP vid status %d/%d lines, %d/%d px\n",
	       G1(0x0), G1(0x4), G1(0x870), DPP1(0x4),
	       rd(0x1090) | rd(0x1094) << 8, rd(0x1098) | rd(0x109C) << 8,
	       rd(0x10AC) | rd(0x10B0) << 8, rd(0x10B4) | rd(0x10B8) << 8);
}

static void dp_video_start(const struct mode *m)
{
	set_pixel_clock(m);
	wrm(Video_Control_4, 0, 1 << 3);		/* BIST off */
	wrm(DP_System_Control_3, 0, 3);
	wrm(Video_Control_2, 0, 1 << 7);		/* VESA range */
	wrm(Video_Control_2, 1 << 4, 7 << 4);		/* 8 bpc */
	wrm(Video_Control_2, 0, 3);			/* RGB */
	wrm(Video_Control_10, 0, 1 << 4);		/* timing from the stream */
	wrm(DP_System_Control_4, 0, 1 << 2);		/* M_VID auto */
	wrm(Video_Control_1, 1 << 7, 1 << 7);		/* VIDEO_EN */
}

static int cmd_scan(int secs, int mi)
{
	const struct mode *m = &modes[mi];
	uint32_t src = g0[0x40 / 4];
	int pw = 1440 < m->hact ? 1440 : m->hact, ph = m->vact;

	d0 = map(DECON0_BASE, 0x2000);
	d2 = map(DECON2_BASE, 0x2000);
	g1 = map(IDMA_G1_BASE, 0x1000);
	dpp1 = map(DPP_G1_BASE, 0x1000);
	if (getenv("DP_SRC"))
		src = strtoul(getenv("DP_SRC"), NULL, 16);

	if (cmd_train())
		return 1;
	dp_video_start(m);
	decon2_init(m);
	/* mirror the panel's current buffer (1440 x 2960 XRGB): top part, centred */
	g1_plane(src, 1440, 2960, 0, 0, pw, ph, (m->hact - pw) / 2, 0);
	decon2_start();
	for (int t = 0; t < secs; t += 5) {
		udelay(t ? 5000000 : 300000);
		decon2_status();
	}
	return 0;
}

static void dump(void)
{
	static const uint32_t regs[] = { 0x18, 0x1C, 0x24, 0x100, 0x104, 0x35C, 0x3C8, 0x3D0,
		0x3DC, 0x608, 0x680, 0x684, 0x688, 0x6C0, 0x900, 0x904, 0x950, 0x954, 0x980,
		0x9A0, 0x1020, 0x1024, 0x102C, 0x1044, 0x1090, 0x1094, 0x1098, 0x109C,
		0x1608, 0x160C, 0x3000, 0x3004, 0x3044, 0x3048 };

	printf("PMU+0x72C 0x%x  PLL_DPU 0x%08x DIV_DECON2 0x%x\n", pmu[PMU_DP_PHY_ISO / 4],
	       cmu[PLL_CON0_PLL_DPU / 4], cmu[DIV_DECON2 / 4]);
	for (unsigned int i = 0; i < sizeof(regs) / 4; i++)
		printf("DP+0x%04x = 0x%08x\n", regs[i], rd(regs[i]));
}

static void hold(int secs)
{
	printf("holding %d s\n", secs);
	fflush(stdout);
	sleep(secs);
}

int main(int argc, char **argv)
{
	const char *cmd = argc > 1 ? argv[1] : "status";

	setvbuf(stdout, NULL, _IOLBF, 0);
	if (getenv("DP_SWSEL"))
		swsel = atoi(getenv("DP_SWSEL"));
	if (getenv("DP_LANES"))
		max_lanes = atoi(getenv("DP_LANES"));
	dp = map(DP_BASE, 0x10000);
	pmu = map(PMU_BASE, 0x1000);
	cmu = map(CMU_DPU1_BASE, 0x4000);
	g0 = map(IDMA_G0_BASE, 0x1000);

	if (!strcmp(cmd, "status")) {
		dump();
		return 0;
	}
	if (!strcmp(cmd, "off")) {
		wrm(Video_Control_1, 0, 1 << 7);
		wrm(Video_Control_4, 0, 1 << 3);
		wr(Phy_Resetn, 0);
		wr(Phy_Enable, 0);
		pmu[PMU_DP_PHY_ISO / 4] &= ~1u;
		printf("off\n");
		return 0;
	}

	dp_init();
	if (!strcmp(cmd, "init")) {
		dump();
		return 0;
	}
	if (!strcmp(cmd, "dpcd"))
		return cmd_dpcd();
	if (!strcmp(cmd, "edid"))
		return cmd_edid();
	if (!strcmp(cmd, "train")) {
		int r = cmd_train();

		dump();
		return r;
	}
	if (!strcmp(cmd, "scan"))
		return cmd_scan(argc > 2 ? atoi(argv[2]) : 15, argc > 3 ? atoi(argv[3]) : 0);
	if (!strcmp(cmd, "bist")) {
		int secs = argc > 2 ? atoi(argv[2]) : 15;
		int mi = argc > 3 ? atoi(argv[3]) : 0;
		uint8_t b[4];

		if (cmd_train())
			return 1;
		bist_start(&modes[mi], 0);
		udelay(200000);
		if (!dpcd_read(0x202, 4, b))
			printf("after video on: lane status %02x %02x align %02x sink %02x\n",
			       b[0], b[1], b[2], b[3]);
		printf("video status: total line %d active line %d\n",
		       rd(0x1090) | rd(0x1094) << 8, rd(0x1098) | rd(0x109C) << 8);
		hold(secs);
		return 0;
	}
	fprintf(stderr, "unknown command %s\n", cmd);
	return 2;
}
