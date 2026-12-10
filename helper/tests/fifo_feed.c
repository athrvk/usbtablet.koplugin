/*
 * fifo_feed.c - PC-only test writer for `kusbtab --selftest --touch-src FIFO`.
 * It plays the role of the planned KOReader plugin: it writes 16-byte armhf
 * struct input_event records (u32 sec, u32 usec, u16 type, u16 code,
 * s32 value, little endian), one whole frame per write(), each frame with
 * the full slot-0 state (SLOT 0, TRACKING_ID, X, Y, SYN_REPORT).
 * The bytes are built by hand, so the native (x86_64) build writes exactly
 * what an armhf writer would. Not used on the Kindle.
 *
 *   gcc -Wall -Wextra -o fifo_feed tests/fifo_feed.c
 *   ./fifo_feed FIFO SCENARIO
 *
 * Scenarios (coordinates in the touch space 0..1235 x 0..1647):
 *   stroke     down (0,0), move (617,823), move (1235,1647), up; 30 ms apart
 *   partial    frames cut into several write()s (5+30+45 bytes, then a frame
 *              one byte per write), all gaps < 100 ms: must reassemble
 *   garbage    5 garbage bytes, then down (100,100), move (200,200), up
 *   die        down (300,300), move (310,310), then exit WITHOUT an up frame
 *   stall      down (400,400), then 1000 ms silence with the FIFO open, exit
 *   keepalive  down (500,500), the same frame every 100 ms for 1 s, up
 *   zerots     ZERO timestamps: down/up at (600,600); then 8 stray zero
 *              bytes written together with down (700,700); then 6 strokes
 *              down/up at (701..706,700), one frame per write, 30 ms apart
 *              (the round-5 review case: must resync, 6 strokes seen)
 *   pen (round 10): Pen control frame, stroke, tap, a silent contact
 *              (watchdog), a contact cut by the writer exiting
 *   tablet / mousepad (round 8, for --tap-click): a mode control frame,
 *              then tap, double tap, slide, tap + tap-drag (see the code)
 *   stray      3 stray bytes + down (800,800) in one write, then (810,800),
 *              (820,800), up; 30 ms apart: (800,800) is lost, the rest seen
 */
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define EV_SYN 0
#define EV_ABS 3
#define EV_MSC 4
#define MSC_RAW 3
#define SYN_REPORT 0
#define ABS_MT_SLOT 0x2f
#define ABS_MT_POSITION_X 0x35
#define ABS_MT_POSITION_Y 0x36
#define ABS_MT_TRACKING_ID 0x39

static int fd = -1;
static uint32_t ts_sec = 1700000000u, ts_usec = 250000u;   /* zerots: 0, 0 */

static size_t rec(uint8_t *b, unsigned type, unsigned code, int32_t value)
{
	uint32_t v[2] = { ts_sec, ts_usec };
	uint32_t val = (uint32_t)value;
	int i;
	for (i = 0; i < 4; i++) {
		b[i] = (uint8_t)(v[0] >> (8 * i));
		b[4 + i] = (uint8_t)(v[1] >> (8 * i));
		b[12 + i] = (uint8_t)(val >> (8 * i));
	}
	b[8] = (uint8_t)type; b[9] = (uint8_t)(type >> 8);
	b[10] = (uint8_t)code; b[11] = (uint8_t)(code >> 8);
	return 16;
}

static size_t frame(uint8_t *b, int id, int x, int y)
{
	size_t o = 0;
	o += rec(b + o, EV_ABS, ABS_MT_SLOT, 0);
	o += rec(b + o, EV_ABS, ABS_MT_TRACKING_ID, id);
	o += rec(b + o, EV_ABS, ABS_MT_POSITION_X, x);
	o += rec(b + o, EV_ABS, ABS_MT_POSITION_Y, y);
	o += rec(b + o, EV_SYN, SYN_REPORT, 0);
	return o;
}

static void put(const uint8_t *b, size_t n)
{
	if (write(fd, b, n) != (ssize_t)n) {
		perror("write");
		exit(1);
	}
}

static void send_frame(int id, int x, int y)
{
	uint8_t b[80];
	put(b, frame(b, id, x, y));
}

static void ms(int m) { usleep((useconds_t)m * 1000); }

int main(int argc, char **argv)
{
	const char *sc;
	int tries;
	uint8_t b[256];
	size_t n, i;

	if (argc != 3) {
		fprintf(stderr, "usage: fifo_feed FIFO stroke|partial|garbage|die|stall|keepalive|zerots|stray|tablet|mousepad|pen\n");
		return 2;
	}
	sc = argv[2];
	signal(SIGPIPE, SIG_IGN);     /* the plugin must do the same */
	for (tries = 0; tries < 50; tries++) {   /* ENXIO: no reader (yet) */
		fd = open(argv[1], O_WRONLY | O_NONBLOCK);
		if (fd >= 0 || errno != ENXIO)
			break;
		ms(20);
	}
	if (fd < 0) {
		perror("open FIFO");
		return 1;
	}
	if (!strcmp(sc, "stroke")) {
		send_frame(1, 0, 0); ms(30);
		send_frame(1, 617, 823); ms(30);
		send_frame(1, 1235, 1647); ms(30);
		send_frame(-1, 1235, 1647);
	} else if (!strcmp(sc, "partial")) {
		n = frame(b, 2, 100, 1600);
		put(b, 5); ms(30);
		put(b + 5, 30); ms(30);
		put(b + 35, n - 35); ms(30);
		n = frame(b, -1, 100, 1600);
		for (i = 0; i < n; i++) { put(b + i, 1); ms(1); }
	} else if (!strcmp(sc, "garbage")) {
		memset(b, 0xff, 5);
		put(b, 5);
		send_frame(3, 100, 100); ms(30);
		send_frame(3, 200, 200); ms(30);
		send_frame(-1, 200, 200);
	} else if (!strcmp(sc, "die")) {
		send_frame(4, 300, 300); ms(30);
		send_frame(4, 310, 310); ms(30);
		/* exit mid-stroke, no up frame */
	} else if (!strcmp(sc, "stall")) {
		send_frame(5, 400, 400);
		ms(1000);
	} else if (!strcmp(sc, "keepalive")) {
		for (i = 0; i < 10; i++) { send_frame(6, 500, 500); ms(100); }
		send_frame(-1, 500, 500);
	} else if (!strcmp(sc, "zerots")) {
		ts_sec = 0; ts_usec = 0;
		send_frame(7, 600, 600); ms(30);
		send_frame(-1, 600, 600); ms(30);
		memset(b, 0, 8);
		n = 8 + frame(b + 8, 8, 700, 700);
		put(b, n); ms(30);
		for (i = 0; i < 6; i++) {
			send_frame(9 + (int)i, 701 + (int)i, 700); ms(30);
			send_frame(-1, 701 + (int)i, 700); ms(30);
		}
	} else if (!strcmp(sc, "stray")) {
		b[0] = 0x01; b[1] = 0x02; b[2] = 0x03;
		n = 3 + frame(b + 3, 20, 800, 800);
		put(b, n); ms(30);
		send_frame(20, 810, 800); ms(30);
		send_frame(20, 820, 800); ms(30);
		send_frame(-1, 820, 800);
	} else if (!strcmp(sc, "tablet") || !strcmp(sc, "mousepad")) {
		/* round 8, for --tap-click: mode control frame first (like the
		 * plugin), then: tap (300,300) 60 ms; 150 ms later a 2nd tap
		 * at (320,310); 600 ms later a slide (600,600)->(800,600) and up;
		 * 600 ms later tap, then tap-drag (900,900)->(1000,900); all
		 * moving frames 20 ms apart */
		n = rec(b, EV_MSC, MSC_RAW, (int32_t)(0x4B540000u | (!strcmp(sc, "tablet") ? 1u : 2u)));
		n += rec(b + n, EV_SYN, SYN_REPORT, 0);
		put(b, n); ms(30);
		send_frame(30, 300, 300); ms(60);
		send_frame(-1, 300, 300); ms(150);
		send_frame(31, 320, 310); ms(50);
		send_frame(-1, 320, 310); ms(600);
		for (i = 0; i <= 10; i++) { send_frame(32, 600 + 20 * (int)i, 600); ms(20); }
		send_frame(-1, 800, 600); ms(600);
		send_frame(33, 900, 900); ms(50);
		send_frame(-1, 900, 900); ms(150);
		for (i = 0; i <= 10; i++) { send_frame(34, 900 + 10 * (int)i, 900); ms(20); }
		send_frame(-1, 1000, 900); ms(100);
	} else if (!strcmp(sc, "pen")) {
		/* round 10, for --tap-click: Pen control frame (m = 3), a stroke
		 * (300,300)->(500,300) 20 ms apart and up; a quick tap at
		 * (400,400); then a contact at (700,700) that goes silent for
		 * 800 ms (the 500 ms watchdog must lift the pen); then a contact at
		 * (900,900) and the writer exits mid-stroke (writer gone) */
		n = rec(b, EV_MSC, MSC_RAW, (int32_t)(0x4B540000u | 3u));
		n += rec(b + n, EV_SYN, SYN_REPORT, 0);
		put(b, n); ms(30);
		for (i = 0; i <= 10; i++) { send_frame(40, 300 + 20 * (int)i, 300); ms(20); }
		send_frame(-1, 500, 300); ms(100);
		send_frame(41, 400, 400); ms(40);
		send_frame(-1, 400, 400); ms(100);
		send_frame(42, 700, 700); ms(800);
		send_frame(43, 900, 900); ms(30);
		send_frame(43, 910, 900); ms(30);
	} else {
		fprintf(stderr, "unknown scenario %s\n", sc);
		return 2;
	}
	close(fd);
	return 0;
}
