// SPDX-License-Identifier: GPL-2.0
/*
 * s8-displayd: power key and idle handling for the Galaxy S8 panel.
 *
 *  - short power key press: display off <-> on
 *  - power key held for LONG_MS: display on, message on tty1, poweroff
 *  - no touch/key input for IDLE s: dim, then display off DIM s later
 *  - volume up/down while the display is on: brightness up/down
 *  - while the display is off the touchscreen is grabbed, so touches do
 *    not reach whatever is on the dark screen (and wake it with -w)
 *  - USB keyboards and mice (plugged in at any time, /dev/input is watched
 *    with inotify) count as activity, and a key press or mouse movement
 *    wakes the display. Their power/volume keys are not handled here.
 *
 * The button device (gpio-keys) is grabbed for good: otherwise the VT
 * keyboard turns the volume keys into escape sequences on the console.
 * While the grab holds, logind does not see the power key either; if
 * this daemon dies the grab goes away and logind's settings apply again
 * (10-s8-powerkey.conf: short press ignored, 5 s hold = poweroff).
 *
 * The display is the backlight class device "panel" (kernel patch 0011).
 *
 * Build: aarch64-linux-gnu-gcc -O2 -static -o s8-displayd s8-displayd.c
 */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

#define BL "/sys/class/backlight/panel/"
#define MAXDEV 32
#define BITS_PER_LONG (8 * sizeof(long))
#define TEST_BIT(b, a) (((a)[(b) / BITS_PER_LONG] >> ((b) % BITS_PER_LONG)) & 1)

static int long_ms = 2000, idle_s = 300, dim_s = 10, wake_on_touch;
static int dim_level = 10;

/* builtin: the phone's own buttons (gpio-keys), the only grabbed device */
struct dev { int fd; int is_touch; int builtin; char path[300]; };
static struct dev devs[MAXDEV];
static int ndev;

static long long now_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1000LL + ts.tv_nsec / 1000000;
}

static void logmsg(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
}

static int read_int(const char *path)
{
	char buf[32] = "";
	int fd = open(path, O_RDONLY), n;

	if (fd < 0)
		return -1;
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	return n > 0 ? atoi(buf) : -1;
}

static int write_int(const char *path, int val)
{
	char buf[32];
	int fd = open(path, O_WRONLY), n, ret;

	if (fd < 0)
		return -1;
	n = snprintf(buf, sizeof(buf), "%d\n", val);
	ret = write(fd, buf, n) == n ? 0 : -1;
	close(fd);
	return ret;
}

static int display_on(void) { return read_int(BL "bl_power") == 0; }

static int saved_brightness = -1;	/* brightness before dimming */

static void undim(void)
{
	if (saved_brightness >= 0)
		write_int(BL "brightness", saved_brightness);
	saved_brightness = -1;
}

static void grab_touch(int grab)
{
	for (int i = 0; i < ndev; i++)
		if (devs[i].is_touch)
			ioctl(devs[i].fd, EVIOCGRAB, grab);
}

static void set_display(int on)
{
	if (on) {
		undim();
		write_int(BL "bl_power", 0);
		grab_touch(0);
	} else {
		grab_touch(1);
		write_int(BL "bl_power", 4);
		undim();	/* restored brightness applies at the next wake */
	}
	logmsg("display %s", on ? "on" : "off");
}

static void dim(void)
{
	int b = read_int(BL "brightness");

	if (b > dim_level) {
		saved_brightness = b;
		write_int(BL "brightness", dim_level);
	}
}

static void step_brightness(int up)
{
	int b = read_int(BL "brightness"), max = read_int(BL "max_brightness");

	if (b < 0 || max <= 0)
		return;
	/* ~20 % steps: luminance is linear, the eye is not */
	if (up)
		b += b / 4 > 1 ? b / 4 : 1;
	else
		b -= b / 5 > 1 ? b / 5 : 1;
	b = b < 0 ? 0 : b > max ? max : b;
	write_int(BL "brightness", b);
}

static void open_device(const char *name)
{
	unsigned long keys[KEY_MAX / BITS_PER_LONG + 1] = {0};
	unsigned long abs[ABS_MAX / BITS_PER_LONG + 1] = {0};
	char devname[64] = "";
	struct dev *v;

	if (strncmp(name, "event", 5) || ndev >= MAXDEV)
		return;
	v = &devs[ndev];
	snprintf(v->path, sizeof(v->path), "/dev/input/%s", name);
	for (int i = 0; i < ndev; i++)
		if (!strcmp(devs[i].path, v->path))
			return;
	v->fd = open(v->path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
	if (v->fd < 0)
		return;
	ioctl(v->fd, EVIOCGNAME(sizeof(devname) - 1), devname);
	ioctl(v->fd, EVIOCGBIT(EV_KEY, sizeof(keys)), keys);
	ioctl(v->fd, EVIOCGBIT(EV_ABS, sizeof(abs)), abs);
	v->builtin = !strcmp(devname, "gpio-keys");
	v->is_touch = TEST_BIT(ABS_MT_POSITION_X, abs);
	if (v->builtin && ioctl(v->fd, EVIOCGRAB, 1))
		logmsg("%s: grab: %s", v->path, strerror(errno));
	if (v->is_touch && !display_on())
		ioctl(v->fd, EVIOCGRAB, 1);
	logmsg("%s: \"%s\"%s%s", v->path, devname,
	       v->builtin ? " buttons" : "", v->is_touch ? " touchscreen" : "");
	ndev++;
}

static void close_device(int i)
{
	logmsg("%s: gone", devs[i].path);
	close(devs[i].fd);
	devs[i] = devs[--ndev];
}

static void open_devices(void)
{
	DIR *d = opendir("/dev/input");
	struct dirent *e;

	if (!d)
		return;
	while ((e = readdir(d)))
		open_device(e->d_name);
	closedir(d);
}

static void inotify_read(int fd)
{
	char buf[4096] __attribute__((aligned(__alignof__(struct inotify_event))));
	ssize_t n = read(fd, buf, sizeof(buf));

	for (char *p = buf; n > 0 && p < buf + n;) {
		struct inotify_event *ev = (struct inotify_event *)p;

		if (ev->len)
			open_device(ev->name);
		p += sizeof(*ev) + ev->len;
	}
}

static void poweroff(void)
{
	int fd;

	logmsg("power key held: powering off");
	if (!display_on())
		set_display(1);
	fd = open("/dev/tty1", O_WRONLY | O_NOCTTY);
	if (fd >= 0) {
		static const char msg[] = "\r\n\r\n   *** Powering off ***\r\n\r\n";

		if (write(fd, msg, sizeof(msg) - 1) < 0)
			logmsg("tty1: %s", strerror(errno));
		close(fd);
	}
	execl("/bin/systemctl", "systemctl", "poweroff", (char *)NULL);
	logmsg("exec systemctl: %s", strerror(errno));
}

static void usage(const char *p)
{
	fprintf(stderr,
		"usage: %s [-l long_press_ms] [-i idle_s (0=never)] [-d dim_s] [-b dim_brightness] [-w]\n"
		"  -w  a touch wakes the display (default: only the power key)\n", p);
	exit(2);
}

int main(int argc, char **argv)
{
	long long power_down_at = -1, last_input = now_ms();
	int opt, dimmed = 0, ino;

	while ((opt = getopt(argc, argv, "l:i:d:b:wh")) != -1) {
		switch (opt) {
		case 'l': long_ms = atoi(optarg); break;
		case 'i': idle_s = atoi(optarg); break;
		case 'd': dim_s = atoi(optarg); break;
		case 'b': dim_level = atoi(optarg); break;
		case 'w': wake_on_touch = 1; break;
		default: usage(argv[0]);
		}
	}
	if (dim_s >= idle_s)
		dim_s = 0;
	if (access(BL "bl_power", W_OK)) {
		logmsg("no " BL " (kernel without the panel backlight driver?)");
		return 1;
	}
	signal(SIGPIPE, SIG_IGN);
	ino = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
	if (ino < 0 || inotify_add_watch(ino, "/dev/input", IN_CREATE | IN_ATTRIB) < 0)
		logmsg("inotify /dev/input: %s (no hotplug)", strerror(errno));
	open_devices();
	if (!display_on())
		grab_touch(1);

	for (;;) {
		struct pollfd pfd[MAXDEV + 1];
		int n_pfd;
		long long t = now_ms(), deadline = -1;
		int timeout, on = display_on();

		if (power_down_at >= 0)
			deadline = power_down_at + long_ms;
		else if (on && idle_s > 0)
			deadline = last_input + (dimmed || !dim_s ?
				   idle_s * 1000LL : (idle_s - dim_s) * 1000LL);
		timeout = deadline < 0 ? -1 : deadline > t ? (int)(deadline - t) : 0;

		for (int i = 0; i < ndev; i++) {
			pfd[i].fd = devs[i].fd;
			pfd[i].events = POLLIN;
		}
		n_pfd = ndev;
		pfd[n_pfd].fd = ino;	/* ignored by poll() when < 0 */
		pfd[n_pfd].events = POLLIN;
		if (poll(pfd, n_pfd + 1, timeout) < 0) {
			if (errno == EINTR)
				continue;
			logmsg("poll: %s", strerror(errno));
			return 1;
		}
		t = now_ms();

		if (power_down_at >= 0 && t >= power_down_at + long_ms) {
			poweroff();
			power_down_at = -1;
		} else if (power_down_at < 0 && on && idle_s > 0) {
			if (!dimmed && dim_s && t >= last_input + (idle_s - dim_s) * 1000LL) {
				dim();
				dimmed = 1;
			} else if (t >= last_input + idle_s * 1000LL) {
				set_display(0);
				dimmed = 0;
			}
		}

		/* back to front: close_device() moves the last entry into i */
		for (int i = n_pfd - 1; i >= 0; i--) {
			struct input_event ev[64];
			ssize_t n;

			if (pfd[i].revents & (POLLERR | POLLHUP | POLLNVAL)) {
				close_device(i);
				continue;
			}
			if (!(pfd[i].revents & POLLIN))
				continue;
			n = read(devs[i].fd, ev, sizeof(ev));
			if (n < 0 && errno == ENODEV) {
				close_device(i);
				continue;
			}
			for (int k = 0; n > 0 && k < n / (ssize_t)sizeof(ev[0]); k++) {
				if (ev[k].type != EV_KEY && ev[k].type != EV_ABS &&
				    ev[k].type != EV_REL)
					continue;
				last_input = t;
				if (dimmed) {
					undim();
					dimmed = 0;
				}
				if (!devs[i].builtin && !devs[i].is_touch) {
					/* USB keyboard/mouse: any key or movement wakes */
					if ((ev[k].type == EV_REL ||
					     (ev[k].type == EV_KEY && ev[k].value == 1)) &&
					    !display_on())
						set_display(1);
					continue;
				}
				if (ev[k].type == EV_KEY && ev[k].code == KEY_POWER) {
					if (ev[k].value == 1) {
						power_down_at = t;
					} else if (ev[k].value == 0 && power_down_at >= 0) {
						power_down_at = -1;
						set_display(!display_on());
					}
				} else if (ev[k].type == EV_KEY && ev[k].value &&
					   (ev[k].code == KEY_VOLUMEUP ||
					    ev[k].code == KEY_VOLUMEDOWN)) {
					if (display_on())
						step_brightness(ev[k].code == KEY_VOLUMEUP);
				} else if (devs[i].is_touch && wake_on_touch &&
					   ev[k].type == EV_KEY && ev[k].code == BTN_TOUCH &&
					   ev[k].value == 1 && !display_on()) {
					set_display(1);
				}
			}
		}
		if (pfd[n_pfd].revents & POLLIN)
			inotify_read(ino);
	}
}
