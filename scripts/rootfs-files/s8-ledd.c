// SPDX-License-Identifier: GPL-2.0
/*
 * s8-ledd: Android-style notification LED for the Galaxy S8.
 *
 * Shows the battery state on the MAX77865 RGB LED (kernel "rgb:status"),
 * with Samsung's colours and patterns:
 *
 *   charging                                  red, solid
 *   full, or held at the charge limit         green, solid
 *   on a charger but not charging (fault)     red, blinking 0.5/0.5 s
 *   on battery at or below LOW %              red, blinking 0.5/5 s
 *   otherwise                                 off
 *
 * An override file (default /run/s8-led) takes priority while it exists:
 *   "R G B"                 solid colour (channel currents 0..255)
 *   "R G B ON_MS OFF_MS"    blinking, e.g. "0 7 15 500 5000" for a
 *                           Samsung-style missed-notification pulse
 * Remove the file to go back to the battery state. Changes to it are
 * picked up within POLL seconds, or at once with SIGHUP.
 *
 * The daemon wakes on power_supply uevents, so plugging in a charger
 * shows within a few seconds (the driver polls the charger every 5 s).
 * Blinking runs in the LED hardware (timer trigger), not here.
 *
 * Build: aarch64-linux-gnu-gcc -O2 -static -o s8-ledd s8-ledd.c
 */
#include <errno.h>
#include <fcntl.h>
#include <linux/netlink.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define LED "/sys/class/leds/rgb:status/"
#define BAT "/sys/class/power_supply/max77865-battery/"
#define CHG "/sys/class/power_supply/max77865-charger/"
#define POLL_S 30

/* Samsung's channel currents for its LED colours (vendor DT ratios). */
#define RED	75, 0, 0
#define GREEN	0, 7, 0

struct pattern { int r, g, b, on_ms, off_ms; };

static int low_pct = 15;
static const char *override_path = "/run/s8-led";

static int read_str(const char *path, char *buf, size_t len)
{
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	ssize_t n;

	if (fd < 0)
		return -1;
	n = read(fd, buf, len - 1);
	close(fd);
	if (n < 0)
		return -1;
	buf[n] = 0;
	buf[strcspn(buf, "\n")] = 0;
	return 0;
}

static int read_int(const char *path, int def)
{
	char buf[32];

	return read_str(path, buf, sizeof(buf)) ? def : atoi(buf);
}

static void write_str(const char *attr, const char *val)
{
	char path[128];
	int fd;

	snprintf(path, sizeof(path), LED "%s", attr);
	fd = open(path, O_WRONLY | O_CLOEXEC);
	if (fd < 0) {
		fprintf(stderr, "s8-ledd: %s: %s\n", path, strerror(errno));
		return;
	}
	if (write(fd, val, strlen(val)) < 0)
		fprintf(stderr, "s8-ledd: %s <- %s: %s\n", path, val, strerror(errno));
	close(fd);
}

static void show(const struct pattern *p)
{
	char buf[48];

	/*
	 * Drop any blink first. "none" only clears the brightness when a
	 * trigger was set, so turn the LED off explicitly as well.
	 */
	write_str("trigger", "none");
	write_str("brightness", "0");
	if (!p->r && !p->g && !p->b)
		return;
	snprintf(buf, sizeof(buf), "%d %d %d", p->r, p->g, p->b);
	write_str("multi_intensity", buf);
	write_str("brightness", "255");
	if (p->on_ms && p->off_ms) {
		write_str("trigger", "timer");
		snprintf(buf, sizeof(buf), "%d", p->on_ms);
		write_str("delay_on", buf);
		snprintf(buf, sizeof(buf), "%d", p->off_ms);
		write_str("delay_off", buf);
	}
}

static struct pattern battery_pattern(void)
{
	struct pattern off = { 0 }, p = { 0 };
	char status[32];
	int online, cap, start;

	if (read_str(BAT "status", status, sizeof(status)))
		return off;
	online = read_int(CHG "online", 0);
	cap = read_int(BAT "capacity", -1);
	start = read_int(BAT "charge_control_start_threshold", 0);

	if (!strcmp(status, "Charging"))
		p = (struct pattern){ RED, 0, 0 };
	else if (!strcmp(status, "Full"))
		p = (struct pattern){ GREEN, 0, 0 };
	else if (online && !strcmp(status, "Not charging"))
		/* Held off by the charge limit, or a charger fault. */
		p = cap >= start ? (struct pattern){ GREEN, 0, 0 }
				 : (struct pattern){ RED, 500, 500 };
	else if (!online && cap >= 0 && cap <= low_pct)
		p = (struct pattern){ RED, 500, 5000 };
	return p;
}

static int override_pattern(struct pattern *p)
{
	char buf[96];
	int n;

	if (read_str(override_path, buf, sizeof(buf)))
		return 0;
	memset(p, 0, sizeof(*p));
	n = sscanf(buf, "%d %d %d %d %d", &p->r, &p->g, &p->b, &p->on_ms, &p->off_ms);
	if (n != 3 && n != 5) {
		fprintf(stderr, "s8-ledd: %s: want \"R G B [ON_MS OFF_MS]\"\n", override_path);
		return 0;
	}
	return 1;
}

/* Only interrupts poll(), so the loop looks again at once. */
static void on_sighup(int sig)
{
	(void)sig;
}

static void on_exit_signal(int sig)
{
	(void)sig;
	write_str("trigger", "none");
	write_str("brightness", "0");
	_exit(0);
}

static int uevent_socket(void)
{
	struct sockaddr_nl sa = { .nl_family = AF_NETLINK, .nl_groups = 1 };
	int fd = socket(AF_NETLINK, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK,
			NETLINK_KOBJECT_UEVENT);

	if (fd < 0)
		return -1;
	if (bind(fd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		close(fd);
		return -1;
	}
	return fd;
}

int main(int argc, char **argv)
{
	struct pattern cur = { -1, -1, -1, -1, -1 }, want;
	struct sigaction sa = { 0 };
	int opt, nl;

	while ((opt = getopt(argc, argv, "l:o:")) != -1) {
		switch (opt) {
		case 'l': low_pct = atoi(optarg); break;
		case 'o': override_path = optarg; break;
		default:
			fprintf(stderr, "usage: s8-ledd [-l low%%] [-o override-file]\n");
			return 2;
		}
	}

	if (access(LED "multi_intensity", W_OK)) {
		fprintf(stderr, "s8-ledd: no %s (kernel patch 0018)\n", LED);
		return 1;
	}

	sa.sa_handler = on_sighup;
	sigaction(SIGHUP, &sa, NULL);
	sa.sa_handler = on_exit_signal;
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);

	nl = uevent_socket();
	if (nl < 0)
		fprintf(stderr, "s8-ledd: no uevent socket (%s), polling\n", strerror(errno));

	for (;;) {
		struct pollfd pfd = { .fd = nl, .events = POLLIN };
		char buf[4096];

		if (!override_pattern(&want))
			want = battery_pattern();
		if (memcmp(&want, &cur, sizeof(want))) {
			show(&want);
			cur = want;
		}

		if (poll(&pfd, nl >= 0, POLL_S * 1000) > 0) {
			/* Drain; any power_supply event means "look again". */
			while (recv(nl, buf, sizeof(buf), 0) > 0)
				;
		}
	}
}
