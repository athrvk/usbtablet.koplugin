/*
 * uinput_feed.c - PC-only test: creates a fake multitouch (protocol B) touch
 * screen with /dev/uinput (needs root, Linux PC / WSL) and plays a short
 * script, so `kusbtab --selftest --input /dev/input/eventN` can be checked
 * without the Kindle.  Not used on the Kindle.
 *
 *   gcc -Wall -Wextra -o uinput_feed tests/uinput_feed.c
 *   sudo ./uinput_feed            (prints the event node, waits 2 s, plays)
 *
 * Script: finger A down in slot 0 at (0,0) -> moves to (1447,1071) ->
 *         finger B down in slot 1 (must NOT move the pointer) ->
 *         A up (pointer button released) -> B moves (ignored) -> B up.
 */
#include <fcntl.h>
#include <linux/uinput.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <dirent.h>

static int fd;
static void emit(int type, int code, int value)
{
	struct input_event e;
	memset(&e, 0, sizeof e);
	e.type = (unsigned short)type; e.code = (unsigned short)code; e.value = value;
	if (write(fd, &e, sizeof e) != sizeof e) perror("write");
}
static void syn(void) { emit(EV_SYN, SYN_REPORT, 0); usleep(50000); }
static void absax(int code, int min, int max)
{
	struct uinput_abs_setup a;
	memset(&a, 0, sizeof a);
	a.code = (unsigned short)code; a.absinfo.minimum = min; a.absinfo.maximum = max;
	ioctl(fd, UI_SET_ABSBIT, code);
	ioctl(fd, UI_ABS_SETUP, &a);
}

int main(void)
{
	struct uinput_setup us;
	char name[64] = "";
	fd = open("/dev/uinput", O_WRONLY | O_NONBLOCK);
	if (fd < 0) { perror("/dev/uinput"); return 1; }
	ioctl(fd, UI_SET_EVBIT, EV_ABS);
	ioctl(fd, UI_SET_EVBIT, EV_KEY);
	ioctl(fd, UI_SET_KEYBIT, BTN_TOUCH);
	ioctl(fd, UI_SET_PROPBIT, INPUT_PROP_DIRECT);
	absax(ABS_MT_SLOT, 0, 1);
	absax(ABS_MT_TRACKING_ID, 0, 65535);
	absax(ABS_MT_POSITION_X, 0, 1447);   /* made-up ranges */
	absax(ABS_MT_POSITION_Y, 0, 1071);
	absax(ABS_X, 0, 1447);
	absax(ABS_Y, 0, 1071);
	memset(&us, 0, sizeof us);
	strcpy(us.name, "kusbtab fake pt_mt");
	us.id.bustype = BUS_VIRTUAL;
	ioctl(fd, UI_DEV_SETUP, &us);
	ioctl(fd, UI_DEV_CREATE);
	if (ioctl(fd, UI_GET_SYSNAME(sizeof name), name) >= 0) {
		DIR *d; struct dirent *de; char p[200];
		snprintf(p, sizeof p, "/sys/devices/virtual/input/%s", name);
		d = opendir(p);
		while (d && (de = readdir(d)))
			if (!strncmp(de->d_name, "event", 5)) printf("/dev/input/%s\n", de->d_name);
		if (d) closedir(d);
	}
	fflush(stdout);
	sleep(2);

	emit(EV_ABS, ABS_MT_SLOT, 0); emit(EV_ABS, ABS_MT_TRACKING_ID, 10);
	emit(EV_ABS, ABS_MT_POSITION_X, 0); emit(EV_ABS, ABS_MT_POSITION_Y, 0);
	emit(EV_KEY, BTN_TOUCH, 1); syn();                         /* A down 0,0 */
	emit(EV_ABS, ABS_MT_POSITION_X, 1447); emit(EV_ABS, ABS_MT_POSITION_Y, 1071); syn(); /* A max */
	emit(EV_ABS, ABS_MT_SLOT, 1); emit(EV_ABS, ABS_MT_TRACKING_ID, 11);
	emit(EV_ABS, ABS_MT_POSITION_X, 700); emit(EV_ABS, ABS_MT_POSITION_Y, 500); syn(); /* B down: no report */
	emit(EV_ABS, ABS_MT_SLOT, 0); emit(EV_ABS, ABS_MT_TRACKING_ID, -1); syn();         /* A up */
	emit(EV_ABS, ABS_MT_SLOT, 1); emit(EV_ABS, ABS_MT_POSITION_X, 800); syn();         /* B moves: no report */
	emit(EV_ABS, ABS_MT_TRACKING_ID, -1); emit(EV_KEY, BTN_TOUCH, 0); syn();           /* B up: no report */
	emit(EV_ABS, ABS_MT_SLOT, 0); emit(EV_ABS, ABS_MT_TRACKING_ID, 12);
	emit(EV_ABS, ABS_MT_POSITION_X, 723); emit(EV_ABS, ABS_MT_POSITION_Y, 535);
	emit(EV_KEY, BTN_TOUCH, 1); syn();                          /* A2 down mid */
	emit(EV_ABS, ABS_MT_TRACKING_ID, -1); emit(EV_KEY, BTN_TOUCH, 0); syn();           /* A2 up */
	sleep(1);
	ioctl(fd, UI_DEV_DESTROY);
	close(fd);
	return 0;
}
