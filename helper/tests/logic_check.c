/*
 * logic_check.c - PC-only unit test of kusbtab's small decision helpers.
 * It #includes kusbtab.c (main() disabled), like ffs_parse_check.c.
 *
 *   ep0_error_action()   which ep0 read/write errors are fatal (review fix 1)
 *   ep1_needs_resend()   resend the latest state after a failed report (fix 8)
 *   restore_lock_owner() live / stale / recycled-pid / empty pid file (fix 7)
 *   now_ms()             64-bit (fix 11); legacy AIO timespec layout (fix 9)
 * Synthetic / FIFO extension:
 *   fifo_decode()        the accepted-record whitelist (round 6)
 *   fifo_feed()          partial-record reassembly; garbage -> pen up and
 *                        discard up to the next EAGAIN (fifo_drained), then
 *                        the next frame is applied; empty-frame rule; zero
 *                        timestamps; stale partial drop; SYN_DROPPED
 *   fifo_hangup()        writer exit: pen-up decision, state reset
 *   fifo_silence_expired 500 ms watchdog
 *   fifo_open_failed()   reopen retry/log rate/give-up schedule; fifo_open
 *                        refuses a symlink and a regular file; umask
 *   touch_resync()       FIFO source: no ioctl, pen up
 *   synth_at()           square inside the range, step size, corners, click
 *                        timing, click in place
 *   ep1_can_submit()     coalescing rule (+ a real AIO run on a temp file)
 *   ep1_holdoff_next()   50 ms doubling to 1 s, reset after a success
 *   ep1_should_cancel()  only a stuck report with a newer state behind it
 *   proc_is_name_tool(), gone_start_scan()  pidof/grep NAME, start retry
 *   gone_find_parent(), gone_count(), gone_update()   --exit-if-gone, with
 *                        fake /proc trees (proc_root) and with real /proc
 *
 * Build/run: make logic   (uses a lock dir under /tmp/kusbtab-logic-test.*)
 */
#define KUSBTAB_NO_MAIN
#define RESTORE_LOCK lockdir
static char lockdir[256];
#include "../kusbtab.c"
#include <sys/prctl.h>

static int fails, checks;
#define CHECK(cond, ...) do { checks++; if (!(cond)) { fails++; \
	printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

/* timestamps written by rec(); zero_ts() switches to all-zero timestamps */
static uint32_t ts_sec = 1700000000u, ts_usec = 123456u;
static void real_ts(void) { ts_sec = 1700000000u; ts_usec = 123456u; }
static void zero_ts(void) { ts_sec = 0; ts_usec = 0; }

/* one 16-byte armhf wire record */
static size_t rec(uint8_t *b, unsigned type, unsigned code, int32_t value)
{
	size_t o = 0;
	o = put32(b, o, ts_sec);            /* tv_sec  */
	o = put32(b, o, ts_usec);           /* tv_usec */
	o = put16(b, o, type);
	o = put16(b, o, code);
	o = put32(b, o, (uint32_t)value);
	return o;
}

/* full slot-0 frame: SLOT 0, TRACKING_ID, X, Y, SYN_REPORT = 80 bytes */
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

static int nframes, nforced, last_down, last_x, last_y;
static void on_frame(struct touch *t, const char *why)
{
	nframes++;
	if (why)
		nforced++;
	last_down = t->down; last_x = t->raw_x; last_y = t->raw_y;
}

/* one read() that returned these n bytes, then one that said EAGAIN */
static void rd(struct fifo_rx *rx, struct touch *t, const uint8_t *b, size_t n, int64_t now)
{
	fifo_feed(rx, t, b, n, now, on_frame);
	fifo_drained(rx);
}

static void decode_ok(unsigned type, unsigned code, int32_t v, int want, const char *what)
{
	uint8_t b[16];
	struct input_event e;
	rec(b, type, code, v);
	CHECK((fifo_decode(b, &e) == 0) == want, "decode %s: %s", what, want ? "accepted" : "rejected");
}

static void fifo_touch(struct touch *t)
{
	memset(t, 0, sizeof *t);
	t->fd = -1; t->evdev = 0; t->nslots = 1;
	t->ax.max = DEFAULT_RANGE_X; t->ay.max = DEFAULT_RANGE_Y;
}

static void fresh(struct fifo_rx *rx, struct touch *t)
{
	memset(rx, 0, sizeof *rx); fifo_touch(t); nframes = 0; nforced = 0;
}

static void fifo_tests(void)
{
	struct fifo_rx rx;
	struct touch t;
	uint8_t b[1024];
	size_t n, i, chunk, k;
	struct input_event e;
	int hx, hy, tsmode, pat, ok;

	/* ---- decode whitelist (round 6) ---- */
	rec(b, EV_ABS, ABS_MT_POSITION_X, -7);
	CHECK(fifo_decode(b, &e) == 0 && e.type == EV_ABS && e.code == ABS_MT_POSITION_X &&
	      e.value == -7, "decode a valid record (negative value)");
	decode_ok(EV_SYN, SYN_REPORT, 0, 1, "SYN_REPORT 0");
	decode_ok(EV_SYN, SYN_REPORT, 1, 0, "SYN_REPORT value 1");
	decode_ok(EV_SYN, SYN_DROPPED, 0, 1, "SYN_DROPPED 0");
	decode_ok(EV_SYN, SYN_MT_REPORT, 0, 1, "SYN_MT_REPORT 0 (ignorable)");
	decode_ok(EV_SYN, SYN_CONFIG, 0, 0, "SYN_CONFIG");
	decode_ok(EV_SYN, 9, 0, 0, "EV_SYN code 9");
	decode_ok(EV_ABS, ABS_MT_SLOT, 0, 1, "ABS_MT_SLOT 0");
	decode_ok(EV_ABS, ABS_MT_SLOT, 63, 1, "ABS_MT_SLOT 63");
	decode_ok(EV_ABS, ABS_MT_SLOT, 64, 0, "ABS_MT_SLOT 64");
	decode_ok(EV_ABS, ABS_MT_SLOT, -1, 0, "ABS_MT_SLOT -1");
	decode_ok(EV_ABS, ABS_MT_TRACKING_ID, -1, 1, "TRACKING_ID -1");
	decode_ok(EV_ABS, ABS_MT_TRACKING_ID, 65535, 1, "TRACKING_ID 65535");
	decode_ok(EV_ABS, ABS_MT_TRACKING_ID, -2, 0, "TRACKING_ID -2");
	decode_ok(EV_ABS, ABS_MT_TRACKING_ID, 65536, 0, "TRACKING_ID 65536");
	decode_ok(EV_ABS, ABS_MT_POSITION_Y, FIFO_POS_LIMIT, 1, "POSITION_Y 2^20");
	decode_ok(EV_ABS, ABS_MT_POSITION_Y, FIFO_POS_LIMIT + 1, 0, "POSITION_Y 2^20+1");
	decode_ok(EV_ABS, ABS_MT_POSITION_X, -FIFO_POS_LIMIT - 1, 0, "POSITION_X -2^20-1");
	decode_ok(EV_ABS, ABS_X, 100, 1, "ABS_X (ignorable)");
	decode_ok(EV_ABS, ABS_Y, 100, 1, "ABS_Y (ignorable)");
	decode_ok(EV_ABS, ABS_PRESSURE, 1, 0, "ABS_PRESSURE");
	/* round 7: the other MT codes 0x30..0x3d are accepted and ignored */
	decode_ok(EV_ABS, ABS_MT_TOUCH_MAJOR, 1, 1, "ABS_MT_TOUCH_MAJOR (ignorable, 0x30)");
	decode_ok(EV_ABS, ABS_MT_ORIENTATION, -5, 1, "ABS_MT_ORIENTATION -5 (ignorable)");
	decode_ok(EV_ABS, ABS_MT_TOOL_TYPE, MT_TOOL_FINGER, 1, "ABS_MT_TOOL_TYPE (ignorable)");
	decode_ok(EV_ABS, ABS_MT_PRESSURE, 40, 1, "ABS_MT_PRESSURE (ignorable)");
	decode_ok(EV_ABS, ABS_MT_DISTANCE, 0, 1, "ABS_MT_DISTANCE (ignorable)");
	decode_ok(EV_ABS, ABS_MT_TOOL_Y, 7, 1, "ABS_MT_TOOL_Y (ignorable, 0x3d)");
	decode_ok(EV_ABS, ABS_MT_PRESSURE, FIFO_POS_LIMIT + 1, 0, "ABS_MT_PRESSURE 2^20+1");
	decode_ok(EV_ABS, ABS_MT_TOOL_Y + 1, 0, 0, "ABS code 0x3e");
	decode_ok(EV_ABS, ABS_MT_SLOT - 1, 0, 0, "ABS code 0x2e");
	decode_ok(EV_ABS, ABS_MAX + 1, 0, 0, "ABS code > ABS_MAX");
	decode_ok(EV_KEY, BTN_TOUCH, 1, 1, "BTN_TOUCH 1");
	decode_ok(EV_KEY, BTN_TOOL_FINGER, 0, 1, "BTN_TOOL_FINGER 0");
	decode_ok(EV_KEY, BTN_TOUCH, 2, 0, "BTN_TOUCH 2");
	decode_ok(EV_KEY, KEY_A, 1, 0, "KEY_A");
	decode_ok(EV_MSC, MSC_TIMESTAMP, 12345, 1, "MSC_TIMESTAMP (ignorable)");
	decode_ok(EV_MSC, MSC_SCAN, 1, 0, "MSC_SCAN");
	decode_ok(0x55, 0, 0, 0, "unknown type");
	rec(b, EV_ABS, ABS_MT_SLOT, 0); put32(b, 4, 1000000);
	CHECK(fifo_decode(b, &e) != 0, "tv_usec >= 1e6 rejected");
#ifdef __arm__
	{   /* the wire format IS the native armhf struct */
		struct input_event ne;
		memset(&ne, 0, sizeof ne);
		ne.type = EV_ABS; ne.code = ABS_MT_POSITION_Y; ne.value = 1647;
		memcpy(b, &ne, sizeof ne);
		CHECK(sizeof ne == FIFO_REC_LEN && fifo_decode(b, &e) == 0 &&
		      e.code == ABS_MT_POSITION_Y && e.value == 1647, "ARM: native input_event bytes decode");
	}
#endif

	/* ---- reassembly: the same frame cut in every chunk size gives one frame ---- */
	n = frame(b, 7, 600, 800);
	for (chunk = 1; chunk <= n; chunk++) {
		fresh(&rx, &t);
		for (i = 0; i < n; i += chunk)
			fifo_feed(&rx, &t, b + i, (n - i < chunk) ? n - i : chunk, 1000, on_frame);
		if (nframes != 1 || !last_down || last_x != 600 || last_y != 800 || rx.have != 0) {
			CHECK(0, "chunk size %zu: frames %d down %d x %d y %d have %zu",
			      chunk, nframes, last_down, last_x, last_y, rx.have);
			break;
		}
	}
	CHECK(chunk > n, "frame reassembled for every chunk size 1..%zu", n);

	/* scaling of the FIFO's own coordinate space (0..1235, 0..1647) */
	touch_scaled(&t, &hx, &hy);
	CHECK(hx == 600 * 32767 / 1235 && hy == 800 * 32767 / 1647, "scaled %d,%d", hx, hy);
	t.raw_x = 1235; t.raw_y = 1647; touch_scaled(&t, &hx, &hy);
	CHECK(hx == 32767 && hy == 32767, "max raw -> 32767");
	opt_swap_xy = 1; touch_scaled(&t, &hx, &hy); opt_swap_xy = 0;
	t.raw_x = 0; opt_invert_x = 1; touch_scaled(&t, &hx, &hy); opt_invert_x = 0;
	CHECK(hx == 32767, "invert-x works on the FIFO source");

	/* ---- zero-timestamp frames, aligned: accepted like any other ---- */
	zero_ts(); fresh(&rx, &t);
	for (i = 0; i < 10; i++) {
		n = frame(b, 1, 100 + (int)i, 200);
		rd(&rx, &t, b, n, 1000 + (int64_t)i * 10);
	}
	CHECK(nframes == 10 && rx.bad == 0 && t.down && t.raw_x == 109,
	      "10 zero-timestamp frames applied (frames %d, bad %u, x %d)", nframes, rx.bad, t.raw_x);
	real_ts();

	/*
	 * ---- stray bytes followed by valid frames resync within one frame ----
	 * For k = 1..15 stray bytes, real and zero timestamps, three stray
	 * patterns, and stray bytes written either together with the next
	 * frame (one read) or alone (own read): pen down at P, then the
	 * stray bytes and frame A, then frame B. B (the first frame after the
	 * drain that follows the garbage) must be applied exactly; the pen
	 * must go up in between (never a false position).
	 */
	ok = 1;
	for (tsmode = 0; tsmode < 2; tsmode++) {
		for (pat = 0; pat < 3; pat++) {
			static const uint8_t pv[3] = { 0x00, 0xff, 0x41 };
			int alone;
			for (alone = 0; alone < 2; alone++) {
				for (k = 1; k < FIFO_REC_LEN; k++) {
					size_t m;
					if (tsmode) zero_ts(); else real_ts();
					fresh(&rx, &t);
					n = frame(b, 9, 10, 20);
					rd(&rx, &t, b, n, 1000);            /* down at (10,20) */
					memset(b, pv[pat], k);
					m = k;
					if (alone) {
						rd(&rx, &t, b, m, 1010);    /* stray bytes alone */
						m = 0;
					}
					m += frame(b + m, 9, 30, 40);       /* frame A */
					rd(&rx, &t, b, m, 1020);
					if (t.down && (t.raw_x != 30 || t.raw_y != 40)) {
						CHECK(0, "k=%zu ts=%d pat=%d alone=%d: false position %d,%d",
						      k, tsmode, pat, alone, t.raw_x, t.raw_y);
						ok = 0;
					}
					n = frame(b, 9, 50, 60);            /* frame B */
					rd(&rx, &t, b, n, 1030);
					if (!(t.down && t.raw_x == 50 && t.raw_y == 60 && rx.have == 0 &&
					      !rx.discard && last_x == 50)) {
						CHECK(0, "k=%zu ts=%d pat=%d alone=%d: frame B not applied (down %d x %d y %d have %zu bad %u)",
						      k, tsmode, pat, alone, t.down, t.raw_x, t.raw_y, rx.have, rx.bad);
						ok = 0;
					}
				}
			}
		}
	}
	real_ts();
	CHECK(ok, "stray 1..15 bytes (real/zero timestamps, 3 patterns, with/without own read): next frame after the drain applied");

	/* the specific case of the round-5 review: zero timestamps, 8 stray
	 * zero bytes immediately followed by frames, each frame in its own
	 * write 30 ms apart. Before round 6 every record then decoded as an
	 * (empty) SYN_REPORT and the reader stayed deaf. */
	zero_ts(); fresh(&rx, &t);
	n = frame(b, 1, 100, 100); rd(&rx, &t, b, n, 1000);
	n = frame(b, -1, 100, 100); rd(&rx, &t, b, n, 1050);
	memset(b, 0, 8); rd(&rx, &t, b, 8, 1100);                    /* 8 stray bytes alone */
	CHECK(fifo_partial_expire(&rx, &t, 1200, on_frame) == 1, "stray 8 bytes dropped as a stale partial after 100 ms");
	memset(b, 0, 8); rd(&rx, &t, b, 8, 1300);                    /* again, now followed by frames */
	{
		int downs = 0;
		for (i = 0; i < 6; i++) {
			n = frame(b, 3 + (int)i, 300 + (int)i, 300);
			rd(&rx, &t, b, n, 1330 + (int64_t)i * 60);
			if (t.down && t.raw_x == 300 + (int)i)
				downs++;
			n = frame(b, -1, 300 + (int)i, 300);
			rd(&rx, &t, b, n, 1360 + (int64_t)i * 60);
		}
		CHECK(downs == 5 && rx.bad == 1 && !t.down,
		      "review case: 5 of 6 strokes seen, exactly one lost to the resync (downs %d, bad %u)", downs, rx.bad);
	}
	real_ts();

	/* an empty frame (SYN_REPORT with nothing before it) is garbage */
	fresh(&rx, &t);
	n = frame(b, 2, 70, 80); rd(&rx, &t, b, n, 1000);
	n = rec(b, EV_SYN, SYN_REPORT, 0);
	fifo_feed(&rx, &t, b, n, 1010, on_frame);
	CHECK(rx.bad == 1 && rx.discard && !t.down && nforced == 1, "empty frame: garbage, pen up at once, discarding");

	/* the discard survives across reads until EAGAIN */
	n = frame(b, 2, 71, 81);
	fifo_feed(&rx, &t, b, n, 1020, on_frame);                    /* no EAGAIN in between */
	CHECK(!t.down && rx.discard, "a frame read before the EAGAIN is discarded too");
	CHECK(fifo_drained(&rx) == 1 && !rx.discard && fifo_drained(&rx) == 0, "EAGAIN ends the discard (once)");
	n = frame(b, 2, 72, 82); rd(&rx, &t, b, n, 1030);
	CHECK(t.down && t.raw_x == 72, "next frame after the drain applied");

	/* garbage inside a frame lifts the pen at once */
	fresh(&rx, &t);
	n = frame(b, 5, 10, 20); rd(&rx, &t, b, n, 1000);
	n = rec(b, EV_ABS, ABS_MT_POSITION_X, 30);
	b[n++] = 0xee;                                 /* one stray byte */
	n += rec(b + n, EV_SYN, SYN_REPORT, 0);
	rd(&rx, &t, b, n, 1010);
	CHECK(!t.down && last_down == 0 && nforced == 1, "desync inside a frame -> pen up (safe)");
	n = frame(b, 5, 40, 50); rd(&rx, &t, b, n, 1020);
	CHECK(t.down && t.raw_x == 40, "next full frame puts the pen down again");

	/* SYN_DROPPED from the writer: FIFO resync without ioctl, pen up */
	n = rec(b, EV_SYN, SYN_DROPPED, 0);
	n += rec(b + n, EV_SYN, SYN_REPORT, 0);
	rd(&rx, &t, b, n, 1030);
	CHECK(!t.down && rx.bad == 1, "SYN_DROPPED + SYN_REPORT on a FIFO -> pen up (not garbage)");

	/* stale partial record */
	fresh(&rx, &t);
	n = frame(b, 6, 1, 2); rd(&rx, &t, b, n, 1900);
	fifo_feed(&rx, &t, b, 10, 2000, on_frame);
	CHECK(rx.have == 10 && t.down, "partial kept");
	CHECK(fifo_partial_expire(&rx, &t, 2099, on_frame) == 0 && rx.have == 10, "partial kept for < 100 ms");
	CHECK(fifo_partial_expire(&rx, &t, 2100, on_frame) == 1 && rx.have == 0 && rx.dropped == 1 &&
	      !t.down && nforced == 1, "partial dropped after 100 ms, pen up");
	n = frame(b, 6, 3, 4); rd(&rx, &t, b, n, 2200);
	CHECK(t.down && t.raw_x == 3 && rx.bad == 0, "the next frame is applied directly (no discard needed)");

	/* round 7: a frame of only ignorable MT records (pressure change of a
	 * finger held still) is a harmless no-op: no garbage, pen stays down,
	 * no report, watchdog refreshed */
	nframes = 0; nforced = 0;
	n = rec(b, EV_ABS, ABS_MT_PRESSURE, 37);
	n += rec(b + n, EV_ABS, ABS_MT_TOUCH_MAJOR, 4);
	n += rec(b + n, EV_SYN, SYN_REPORT, 0);
	rd(&rx, &t, b, n, 2300);
	CHECK(t.down && t.raw_x == 3 && rx.bad == 0 && nframes == 0 && rx.last_rx == 2300,
	      "ignorable-only frame: no-op, pen stays down, no report, watchdog refreshed");
	/* raw panel style frame with the ignorable codes mixed in: applied */
	n = rec(b, EV_ABS, ABS_MT_SLOT, 0);
	n += rec(b + n, EV_ABS, ABS_MT_TOOL_TYPE, MT_TOOL_FINGER);
	n += rec(b + n, EV_ABS, ABS_MT_POSITION_X, 9);
	n += rec(b + n, EV_ABS, ABS_MT_PRESSURE, 20);
	n += rec(b + n, EV_ABS, ABS_MT_DISTANCE, 0);
	n += rec(b + n, EV_SYN, SYN_REPORT, 0);
	rd(&rx, &t, b, n, 2310);
	CHECK(t.down && t.raw_x == 9 && rx.bad == 0 && nframes == 1 && nforced == 0,
	      "frame with ignorable codes mixed in: position applied, no garbage");
	/* a still-unknown code is still garbage and lifts the pen */
	n = rec(b, EV_ABS, ABS_PRESSURE, 20);
	n += rec(b + n, EV_SYN, SYN_REPORT, 0);
	rd(&rx, &t, b, n, 2320);
	CHECK(!t.down && rx.bad == 1 && nforced == 1, "ABS_PRESSURE (0x18) is still garbage: pen up");

	/* writer exit */
	t.down = 1; rx.have = 7; t.dropping = 1; t.cur_slot = 1; rx.discard = 1;
	CHECK(fifo_hangup(&rx, &t) == 1, "hangup while down -> send pen-up");
	CHECK(!t.down && rx.have == 0 && !t.dropping && t.cur_slot == 0 && !rx.discard, "hangup resets state");
	CHECK(fifo_hangup(&rx, &t) == 0, "hangup while up -> nothing to send");

	/* silence watchdog */
	CHECK(fifo_silence_expired(1, 1000, 1499) == 0, "499 ms silence: keep");
	CHECK(fifo_silence_expired(1, 1000, 1500) == 1, "500 ms silence while down: pen up");
	CHECK(fifo_silence_expired(1, 1000, 1100) == 0, "a 100 ms keepalive gap is far from the watchdog");
	CHECK(fifo_silence_expired(0, 1000, 99999) == 0, "silence while up: nothing");

	/* resync of a FIFO touch never ioctls (fd -1) and lifts the pen */
	fifo_touch(&t); t.down = 1;
	touch_resync(&t);
	CHECK(!t.down && t.changed, "touch_resync(FIFO) -> pen up, no ioctl");
}

/* D5: reopen retry / log rate / give-up schedule, and the open checks */
static void fifo_path_tests(void)
{
	struct fifo_src f;
	struct touch t;
	char dir[] = "/tmp/kusbtab-logic-fifo.XXXXXX", path[300], other[300];
	struct stat st;
	int64_t now;
	int logs = 0, i;
	mode_t um;

	memset(&f, 0, sizeof f);
	for (i = 1, now = 1000; i <= FIFO_OPEN_MAX_FAILS; i++, now += FIFO_HUP_BACKOFF_MS) {
		logs += fifo_open_failed(&f, now);
		if (i == 1)
			CHECK(logs == 1 && f.skip_until == now + FIFO_HUP_BACKOFF_MS, "first failure logged, retry in 1 s");
		if (i == FIFO_OPEN_MAX_FAILS - 1)
			CHECK(!f.disabled, "not given up after %d failures", i);
	}
	CHECK(f.disabled && f.open_fails == FIFO_OPEN_MAX_FAILS, "given up after %d failures in a row", FIFO_OPEN_MAX_FAILS);
	CHECK(logs == 2, "%d failures 1 s apart log only 2 lines (t=0 and t=30 s), got %d", FIFO_OPEN_MAX_FAILS, logs);
	{
		struct touch tt;
		memset(&tt, 0, sizeof tt); tt.fd = -1;
		CHECK(fifo_timeout(&f, &tt, 999999, 100) == 100, "given-up FIFO adds no retry timer (no 1 ms spin)");
		f.disabled = 0; f.skip_until = 0;
		CHECK(fifo_timeout(&f, &tt, 999999, 100) == 1, "(control: a pending retry would shorten the timeout)");
	}

	if (!mkdtemp(dir)) { CHECK(0, "mkdtemp"); return; }
	snprintf(path, sizeof path, "%s/kusbtab.fifo", dir);
	snprintf(other, sizeof other, "%s/other.fifo", dir);
	memset(&f, 0, sizeof f); f.path = path; fifo_touch(&t);
	um = umask(0);                                 /* hostile umask */
	CHECK(fifo_create(&f) == 0, "fifo_create");
	CHECK(umask(um) == 0, "umask restored after mkfifo");
	CHECK(lstat(path, &st) == 0 && S_ISFIFO(st.st_mode) && (st.st_mode & 0777) == 0600,
	      "FIFO mode 0600 even with umask 0 (mode %o)", (unsigned)(st.st_mode & 0777));
	CHECK(fifo_open(&f, &t, 1000) == 0 && t.fd >= 0 && f.open_fails == 0, "own FIFO opens");
	close(t.fd); t.fd = -1;

	unlink(path); mkfifo(other, 0600); if (symlink(other, path) < 0) CHECK(0, "symlink");
	CHECK(fifo_open(&f, &t, 2000) < 0 && t.fd < 0 && f.open_fails == 1, "symlink at the path refused (O_NOFOLLOW)");
	unlink(path);
	{ FILE *fp = fopen(path, "w"); if (fp) { fputs("data\n", fp); fclose(fp); } }
	CHECK(fifo_open(&f, &t, 3000) < 0 && t.fd < 0 && f.open_fails == 2, "regular file at the path refused (fstat)");
	fifo_remove(&f);
	CHECK(lstat(path, &st) == 0 && S_ISREG(st.st_mode), "fifo_remove leaves a regular file alone");
	unlink(path);
	CHECK(fifo_open(&f, &t, 4000) < 0 && f.open_fails == 3, "missing FIFO: open fails, retried later");
	mkfifo(path, 0600);
	CHECK(fifo_open(&f, &t, 5000) == 0 && f.open_fails == 0, "success resets the failure count");
	close(t.fd);
	f.created = 1; fifo_remove(&f);
	CHECK(lstat(path, &st) != 0, "fifo_remove removes our FIFO");
	unlink(other); rmdir(dir);
}

static void synth_tests(void)
{
	int64_t t;
	int px = -1, py = -1, pdown = 0, down, x, y, side, pside = -1, corners = 0;
	int ok_range = 1, ok_step = 1, ok_click = 1, ok_still = 1, ndown = 0;
	int sx, sy;

	/* no clicks: corners every 2 s */
	synth_at(0, 0, &down, &x, &y);
	CHECK(x == 8191 && y == 8191 && !down, "t=0 corner (8191,8191)");
	synth_at(2000, 0, &down, &x, &y);
	CHECK(x == 24575 && y == 8191, "t=2 s corner (24575,8191)");
	synth_at(4000, 0, &down, &x, &y);
	CHECK(x == 24575 && y == 24575, "t=4 s corner (24575,24575)");
	synth_at(6000, 0, &down, &x, &y);
	CHECK(x == 8191 && y == 24575, "t=6 s corner (8191,24575)");
	synth_at(8000, 0, &down, &x, &y);
	CHECK(x == 8191 && y == 8191, "t=8 s back at the start");
	for (t = 0; t < 600000; t += 10) {
		synth_at(t, 0, &down, &x, &y);
		if (down) ok_click = 0;
	}
	CHECK(ok_click, "click-every 0: never down");

	/* click every 5 s, 10 minutes, 10 ms resolution */
	ok_click = 1;
	for (t = 0; t < 600000; t += 10) {
		int exp_down;
		side = synth_at(t, 5, &down, &x, &y);
		if (x < SYN_LO || x > SYN_HI || y < SYN_LO || y > SYN_HI || x < 0 || y < 0 ||
		    x > 32767 || y > 32767)
			ok_range = 0;
		if (px >= 0 && (abs(x - px) > 410 || abs(y - py) > 410))
			ok_step = 0;
		exp_down = t >= 5000 && t % 5000 < 300;
		if (down != exp_down)
			ok_click = 0;
		if (down && pdown && (x != px || y != py))
			ok_still = 0;
		if (down && !pdown)
			ndown++;
		if (side != pside) { corners++; pside = side; }
		px = x; py = y; pdown = down;
	}
	CHECK(ok_range, "always inside 25%%..75%% of 0..32767");
	CHECK(ok_step, "no jump > 410 units per 50 ms step (smooth, also across clicks)");
	CHECK(ok_click, "button down exactly 300 ms every 5 s from t=5 s");
	CHECK(ok_still, "pointer does not move while the button is down (click, not drag)");
	CHECK(ndown == 119, "119 clicks in 600 s (got %d)", ndown);
	CHECK(corners > 250, "corners passed: %d", corners);
	synth_at(5000, 5, &down, &sx, &sy);
	synth_at(5299, 5, &down, &x, &y);
	CHECK(down && x == sx && y == sy, "click at a fixed point");
	synth_at(5300, 5, &down, &x, &y);
	CHECK(!down && x == sx && y == sy, "after the click the square continues from there");
	CHECK(synth_next_step_ms(0) == 50 && synth_next_step_ms(49) == 1 &&
	      synth_next_step_ms(50) == 50, "step timer");
}

static void ep1_tests(void)
{
	char path[] = "/tmp/kusbtab-logic-aio.XXXXXX";
	uint8_t got[REPORT_LEN], want[REPORT_LEN];
	struct pollfd p;
	int fd;

	CHECK(ep1_can_submit(1, 0, 0, 1, 100, 100) == 1, "idle + pending -> submit");
	CHECK(ep1_can_submit(1, 0, 1, 1, 100, 0) == 0, "in flight -> wait (coalesce)");
	CHECK(ep1_can_submit(1, 0, 0, 0, 100, 0) == 0, "nothing new -> nothing");
	CHECK(ep1_can_submit(0, 0, 0, 1, 100, 0) == 0, "not enabled -> nothing");
	CHECK(ep1_can_submit(1, 1, 0, 1, 100, 0) == 0, "suspended -> nothing");
	CHECK(ep1_can_submit(1, 0, 0, 1, 99, 100) == 0, "resend holdoff");

	/* real AIO on a temp file, through the real ep1_try_send/ep1_reap */
	fd = mkstemp(path);
	memset(&A, 0, sizeof A);
	A.ep1 = fd;
	A.efd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
	if (fd < 0 || A.efd < 0 || sys_io_setup(4, &A.ctx) < 0) {
		printf("SKIP AIO coalescing run (io_setup: %s)\n", strerror(errno));
		if (fd >= 0) { close(fd); unlink(path); }
		return;
	}
	A.enabled = 1;
	make_report(A.report, 0, 0, 0);
	set_report(1, 100, 200);
	ep1_try_send();
	CHECK(A.submits == 1 && A.inflight, "first state submitted");
	set_report(1, 101, 201);
	set_report(1, 102, 202);
	set_report(0, 103, 203);
	ep1_try_send();
	ep1_try_send();
	CHECK(A.submits == 1, "no submit while one is in flight (submits %u)", A.submits);
	p.fd = A.efd; p.events = POLLIN;
	poll(&p, 1, 2000);
	ep1_reap();
	CHECK(!A.inflight, "completion reaped");
	CHECK(pread(fd, got, REPORT_LEN, 0) == REPORT_LEN, "read back");
	make_report(want, 1, 100, 200);
	CHECK(memcmp(got, want, REPORT_LEN) == 0, "first report written");
	ep1_try_send();
	CHECK(A.submits == 2, "then exactly one more submit (submits %u)", A.submits);
	poll(&p, 1, 2000);
	ep1_reap();
	CHECK(pread(fd, got, REPORT_LEN, 0) == REPORT_LEN, "read back");
	make_report(want, 0, 103, 203);
	CHECK(memcmp(got, want, REPORT_LEN) == 0, "only the NEWEST state (pen up) was sent");
	ep1_try_send();
	CHECK(A.submits == 2, "nothing pending -> no further submit");
	close(A.efd); close(fd); unlink(path);
	memset(&A, 0, sizeof A);
}

/* ======================= round 8: --tap-click ========================== */

/* recorder for the tap layer's output */
struct recev { char k; int btn, x, y; const char *why; };
static struct recev R[512];
static int nr;
static void rec_abs(int btn, int hx, int hy, const char *why)
{ if (nr < 512) R[nr++] = (struct recev){ 'A', btn, hx, hy, why }; }
static void rec_relb(int btn, const char *why)
{ if (nr < 512) R[nr++] = (struct recev){ 'B', btn, 0, 0, why }; }
static void rec_move(int dx, int dy)
{ if (nr < 512) R[nr++] = (struct recev){ 'M', 0, dx, dy, NULL }; }
static void rec_pen(int flags, int hx, int hy, const char *why)
{ if (nr < 512) R[nr++] = (struct recev){ 'P', flags, hx, hy, why }; }
static const struct tap_out REC = { rec_abs, rec_relb, rec_move, rec_pen };

/* absolute button transitions recorded so far: "1@x,y 0@x,y ..." */
static int abs_edges(int *btn, int *x, int *y, int max)
{
	int i, n = 0, cur = 0;
	for (i = 0; i < nr; i++)
		if (R[i].k == 'A' && R[i].btn != cur) {
			cur = R[i].btn;
			if (n < max) { btn[n] = cur; x[n] = R[i].x; y[n] = R[i].y; }
			n++;
		}
	return n;
}
static int count_k(char k) { int i, n = 0; for (i = 0; i < nr; i++) n += R[i].k == k; return n; }
static int sum_moves(int *dy)
{ int i, s = 0; *dy = 0; for (i = 0; i < nr; i++) if (R[i].k == 'M') { s += R[i].x; *dy += R[i].y; } return s; }

static struct tap TT;
static int SX(int x) { return x * 32767 / 1235; }
static int SY(int y) { return y * 32767 / 1647; }
/* one frame at time t (finger down/up at raw x,y) */
static void tf(int down, int x, int y, int64_t t) { tap_frame(&TT, &REC, down, x, y, SX(x), SY(y), t, NULL); }
static void tabort(int x, int y, int64_t t, const char *why) { tap_frame(&TT, &REC, 0, x, y, SX(x), SY(y), t, why); }
/* finger held still from t0 to t1 with 50 ms keepalive frames */
static void hold(int x, int y, int64_t t0, int64_t t1) { int64_t t; for (t = t0; t <= t1; t += 50) tf(1, x, y, t); }
static void reset_tap(int rel, int gain) { tap_init(&TT, rel, gain); nr = 0; }

static void tap_tests(void)
{
	int b[16], x[16], y[16], n, i, ok;

	/* tap: click at the landing point, released 50 ms after the lift */
	reset_tap(0, 200);
	tf(1, 100, 100, 1000); tf(1, 105, 103, 1040); tf(0, 106, 104, 1120);
	n = abs_edges(b, x, y, 16);
	CHECK(n == 1 && b[0] == 1 && x[0] == SX(100) && y[0] == SY(100), "tap: button down on lift at the landing point (n %d)", n);
	CHECK(tap_due(&TT) == 1170, "tap: release due 50 ms after the lift (%lld)", (long long)tap_due(&TT));
	tap_tick(&TT, &REC, 1169);
	CHECK(abs_edges(b, x, y, 16) == 1, "tap: still down at +49 ms");
	tap_tick(&TT, &REC, 1170);
	n = abs_edges(b, x, y, 16);
	CHECK(n == 2 && b[1] == 0 && x[1] == SX(100) && y[1] == SY(100) && tap_due(&TT) == -1, "tap: button up at +50 ms, same point");
	CHECK(TT.clicks == 1 && TT.dclicks == 0, "tap: 1 click counted");
	/* while the finger was down the button was up and the pointer followed */
	ok = 1;
	for (i = 0; i < nr && !(R[i].k == 'A' && R[i].btn); i++)
		if (R[i].btn) ok = 0;
	CHECK(ok && R[1].x == SX(105), "tap: positions sent with button UP while touching");

	/* tap limits: 249 ms and 24 units is a tap, 250 ms or 25 units is not */
	reset_tap(0, 200);
	tf(1, 500, 500, 0); tf(1, 524, 500, 100); tf(0, 524, 500, 249);
	CHECK(abs_edges(b, x, y, 16) == 1, "24 units, 249 ms: tap");
	reset_tap(0, 200);
	tf(1, 500, 500, 0); tf(0, 500, 500, 250);
	CHECK(abs_edges(b, x, y, 16) == 0 && TT.clicks == 0, "250 ms: no click");
	reset_tap(0, 200);
	tf(1, 500, 500, 0); tf(1, 515, 520, 50); tf(0, 500, 500, 100);
	CHECK(abs_edges(b, x, y, 16) == 0, "moved 25 units (15,20) and came back: no click");

	/* long press: held 1 s still, no button at all */
	reset_tap(0, 200);
	hold(300, 300, 0, 1000); tf(0, 300, 300, 1020);
	CHECK(abs_edges(b, x, y, 16) == 0 && tap_due(&TT) == -1, "long press: no button");

	/* slide: pointer moves, button never down */
	reset_tap(0, 200);
	tf(1, 100, 100, 0);
	for (i = 1; i <= 20; i++) tf(1, 100 + 10 * i, 100, 12 * i);
	tf(0, 300, 100, 260);
	CHECK(abs_edges(b, x, y, 16) == 0, "slide: button never down");
	CHECK(R[nr - 1].k == 'A' && R[nr - 1].x == SX(300) && R[nr - 2].x == SX(300), "slide: pointer followed to the end");

	/* double tap: second click at the FIRST tap's point */
	reset_tap(0, 200);
	tf(1, 100, 100, 0); tf(0, 102, 101, 90); tap_tick(&TT, &REC, 140);
	tf(1, 140, 130, 340); tf(1, 141, 131, 380); tf(0, 141, 131, 420); tap_tick(&TT, &REC, 470);
	n = abs_edges(b, x, y, 16);
	CHECK(n == 4 && b[2] == 1 && x[2] == SX(100) && y[2] == SY(100) && x[3] == SX(100),
	      "double tap (gap 250 ms, 50 units away): 2nd click at the 1st tap's point (n %d)", n);
	CHECK(TT.clicks == 2 && TT.dclicks == 1, "double tap counted");
	/* triple: chains at the same point */
	tf(1, 120, 100, 600); tf(0, 120, 100, 650); tap_tick(&TT, &REC, 700);
	n = abs_edges(b, x, y, 16);
	CHECK(n == 6 && x[4] == SX(100) && TT.dclicks == 2, "triple tap: 3rd click there too");

	/* window limits */
	reset_tap(0, 200);
	tf(1, 100, 100, 0); tf(0, 100, 100, 50); tap_tick(&TT, &REC, 100);
	tf(1, 160, 100, 450); tf(0, 160, 100, 500); tap_tick(&TT, &REC, 550);   /* 60 units, gap 400 */
	n = abs_edges(b, x, y, 16);
	CHECK(n == 4 && x[2] == SX(100), "gap 400 ms, 60 units: still a double tap");
	reset_tap(0, 200);
	tf(1, 100, 100, 0); tf(0, 100, 100, 50); tap_tick(&TT, &REC, 100);
	tf(1, 100, 100, 451); tf(0, 100, 100, 500); tap_tick(&TT, &REC, 550);
	CHECK(TT.dclicks == 0 && TT.clicks == 2, "gap 401 ms: two single clicks");
	reset_tap(0, 200);
	tf(1, 100, 100, 0); tf(0, 100, 100, 50); tap_tick(&TT, &REC, 100);
	tf(1, 161, 100, 200); tf(0, 161, 100, 250); tap_tick(&TT, &REC, 300);
	n = abs_edges(b, x, y, 16);
	CHECK(TT.dclicks == 0 && n == 4 && x[2] == SX(161), "61 units away: single click at its own point");

	/* tap-drag: tap, then touch near it and slide: button held until lift */
	reset_tap(0, 200);
	tf(1, 100, 100, 0); tf(0, 100, 100, 60); tap_tick(&TT, &REC, 110);
	tf(1, 110, 105, 300); tf(1, 130, 105, 320); tf(1, 160, 110, 340);
	n = abs_edges(b, x, y, 16);
	CHECK(n == 3 && b[2] == 1 && x[2] == SX(110) && y[2] == SY(105), "tap-drag: button down at the 2nd landing point once it moved 30 units");
	CHECK(R[nr - 1].k == 'A' && R[nr - 1].btn == 1 && R[nr - 1].x == SX(160), "tap-drag: pointer moves with the button down");
	for (i = 0; i < 10; i++) tf(1, 160 + 20 * i, 110, 360 + 20 * i);
	tf(0, 340, 110, 600);
	n = abs_edges(b, x, y, 16);
	CHECK(n == 4 && b[3] == 0 && x[3] == SX(340) && TT.drags == 1 && TT.clicks == 1, "tap-drag: released at the lift point; no extra click");
	CHECK(tap_due(&TT) == -1, "tap-drag: no click timer after a drag");
	/* tap then touch-and-hold (still) beyond 250 ms: drag too */
	reset_tap(0, 200);
	tf(1, 100, 100, 0); tf(0, 100, 100, 60); tap_tick(&TT, &REC, 110);
	hold(100, 100, 200, 400);
	CHECK(abs_edges(b, x, y, 16) == 2, "tap then hold 200 ms: not yet");
	tf(1, 100, 100, 450);
	n = abs_edges(b, x, y, 16);
	CHECK(n == 3 && b[2] == 1, "tap then hold 250 ms: button down (drag)");
	tf(0, 100, 100, 470);
	CHECK(abs_edges(b, x, y, 16) == 4 && TT.drags == 1, "tap-hold-lift: released");

	/* a new contact during the 50 ms click hold: nothing sent until the release */
	reset_tap(0, 200);
	tf(1, 100, 100, 0); tf(0, 100, 100, 60);
	i = nr;
	tf(1, 500, 600, 80); tf(1, 505, 600, 95);      /* far away, small move */
	CHECK(nr == i, "during the click hold: positions of a new contact are held back (%d new)", nr - i);
	tap_tick(&TT, &REC, 110);
	n = abs_edges(b, x, y, 16);
	CHECK(n == 2 && x[1] == SX(100) && R[nr - 1].btn == 0 && R[nr - 1].x == SX(505),
	      "at +50 ms: release at the click point, then the new contact's position");
	/* ... and a lift inside the hold ends it early, in order */
	reset_tap(0, 200);
	tf(1, 100, 100, 0); tf(0, 100, 100, 60); tf(1, 300, 300, 70); tf(0, 300, 300, 100);
	n = abs_edges(b, x, y, 16);
	CHECK(n == 3 && b[1] == 0 && x[1] == SX(100) && b[2] == 1 && x[2] == SX(300), "2nd tap inside the hold: release first, then its own click");

	/* aborts: never a click, button released, window closed */
	reset_tap(0, 200);
	tf(1, 100, 100, 0); tabort(100, 100, 80, "silence watchdog");
	CHECK(abs_edges(b, x, y, 16) == 0 && TT.clicks == 0 && TT.aborts == 1, "abort of a short contact: no click");
	reset_tap(0, 200);
	tf(1, 100, 100, 0); tf(0, 100, 100, 60); tap_tick(&TT, &REC, 110);
	tf(1, 100, 100, 200); tf(1, 140, 100, 220);                 /* tap-drag: down */
	tabort(140, 100, 300, "FIFO writer gone");
	n = abs_edges(b, x, y, 16);
	CHECK(n == 4 && b[3] == 0 && TT.aborts == 1 && TT.clicks == 1, "writer gone mid-drag: button released, no click");
	tf(1, 100, 100, 350); tf(0, 100, 100, 400); tap_tick(&TT, &REC, 450);
	CHECK(TT.dclicks == 0, "after an abort the double-tap window is closed");
	reset_tap(0, 200);
	tf(1, 100, 100, 0); tf(0, 100, 100, 60);
	tabort(0, 0, 70, "garbage");
	n = abs_edges(b, x, y, 16);
	CHECK(n == 2 && b[1] == 0 && tap_due(&TT) == -1, "abort during the click hold: release at once");
	reset_tap(0, 200);
	tabort(0, 0, 10, "silence watchdog");
	CHECK(abs_edges(b, x, y, 16) == 0 && TT.aborts == 0, "abort while idle: nothing");
	/* mode change mid-drag releases in the old mode */
	reset_tap(0, 200);
	tf(1, 100, 100, 0); tf(0, 100, 100, 60); tap_tick(&TT, &REC, 110);
	tf(1, 100, 100, 200); tf(1, 140, 100, 220);
	tap_set_mode(&TT, &REC, 1);
	n = abs_edges(b, x, y, 16);
	CHECK(n == 4 && b[3] == 0 && TT.rel == 1 && TT.btn == 0, "mode change mid-drag: absolute button released, then relative");
}

static void rel_tests(void)
{
	int dy, s, i;

	/* landing does not move; a slide moves by the (scaled) finger delta */
	reset_tap(1, 200);
	tf(1, 500, 500, 0);
	CHECK(nr == 0, "mousepad: landing sends nothing");
	tf(1, 510, 500, 12);
	CHECK(nr == 0, "mousepad: 10 units (tap candidate): motion held back");
	tf(1, 540, 500, 24);
	s = sum_moves(&dy);
	CHECK(count_k('B') == 0 && s >= 80 && s <= 120 && dy == 0, "mousepad: after 40 units the held motion is sent (%d counts, gain 2)", s);
	for (i = 1; i <= 10; i++) tf(1, 540, 500 - 5 * i, 24 + 12 * i);
	tf(0, 540, 450, 200);
	s = sum_moves(&dy);
	CHECK(dy <= -100 && dy >= -150 && count_k('B') == 0, "mousepad: slide up 50 units -> dy %d, no button", dy);

	/* tap: click, no motion at all */
	reset_tap(1, 200);
	tf(1, 500, 500, 0); tf(1, 503, 498, 30); tf(0, 503, 498, 90); tap_tick(&TT, &REC, 140);
	CHECK(count_k('M') == 0 && count_k('B') == 2 && R[0].btn == 1 && R[1].btn == 0, "mousepad tap: button down/up, pointer not moved");
	/* double tap: two clicks, still no motion */
	tf(1, 520, 510, 300); tf(1, 522, 512, 320); tf(0, 522, 512, 380); tap_tick(&TT, &REC, 430);
	CHECK(count_k('M') == 0 && count_k('B') == 4 && TT.dclicks == 1, "mousepad double tap: 2 clicks, no motion");
	/* tap-drag: button down BEFORE the held motion, release after */
	reset_tap(1, 200);
	tf(1, 500, 500, 0); tf(0, 500, 500, 60); tap_tick(&TT, &REC, 110);
	nr = 0;
	tf(1, 505, 500, 250); tf(1, 520, 500, 262); tf(1, 540, 500, 274); tf(1, 560, 500, 286); tf(0, 560, 500, 300);
	CHECK(nr >= 4 && R[0].k == 'B' && R[0].btn == 1 && R[1].k == 'M' && R[nr - 1].k == 'B' && R[nr - 1].btn == 0,
	      "mousepad tap-drag: button down, motion, button up (in that order)");
	s = sum_moves(&dy);
	CHECK(s > 100 && TT.drags == 1, "mousepad tap-drag moved %d counts", s);
	/* sub-count remainders: 64 frames of 1 unit at gain 100 -> 65 counts */
	reset_tap(1, 100);
	tf(1, 0, 0, 0); tf(1, 0, 30, 10);                /* leave the tap candidate state */
	nr = 0;
	for (i = 1; i <= 64; i++) tf(1, i, 30, 10 + i);
	s = sum_moves(&dy);
	CHECK(s == 64 && dy == 0, "remainders kept: 64 x 1 unit -> %d counts (want 64)", s);
	/* no acceleration: a fast frame scales like a slow one */
	{
		struct tap a; int cx, cy;
		tap_init(&a, 1, 200);
		tap_rel_counts(&a, 100, 0, &cx, &cy);
		CHECK(cx == 200 && cy == 0, "100 units in one frame at gain 2 -> 200 counts (%d)", cx);
		tap_init(&a, 1, 200);
		tap_rel_counts(&a, -1, 0, &cx, &cy);
		tap_rel_counts(&a, -1, 0, &cx, &cy);
		CHECK(cx == -2 && MOUSE_GAIN_DEFAULT == 100, "negative deltas truncate toward zero with remainder (%d)", cx);
	}
}

/* the tap layer behind the real FIFO parser (watchdog, hangup, resync) */
static int64_t tnow;
static int ctl_mode_seen;
static void ctl_rec(int m) { ctl_mode_seen = m; }
static void tap_emit_adapter(struct touch *t, const char *why)
{
	int hx, hy;
	touch_scaled(t, &hx, &hy);
	tap_frame(&TT, &REC, t->down, t->raw_x, t->raw_y, hx, hy, tnow,
		  why ? why : (t->forced ? "resync" : NULL));
	t->forced = 0;
}
static void tap_fifo_tests(void)
{
	struct fifo_src f;
	struct touch t;
	uint8_t b[256];
	size_t n;
	int bb[8], x[8], y[8];

	/* watchdog mid-contact (short contact): pen up, NO click */
	memset(&f, 0, sizeof f); fifo_touch(&t); reset_tap(0, 200);
	tnow = 1000; n = frame(b, 7, 100, 100); fifo_feed(&f.rx, &t, b, n, tnow, tap_emit_adapter); fifo_drained(&f.rx);
	tnow = 1100; fifo_timers(&f, &t, tnow, tap_emit_adapter);
	CHECK(t.down, "(control) 100 ms silence: still down");
	tnow = 1500; fifo_timers(&f, &t, tnow, tap_emit_adapter);
	CHECK(!t.down && abs_edges(bb, x, y, 8) == 0 && TT.aborts == 1, "silence watchdog after a short contact: no click");
	/* hangup mid tap-drag: button released, no click */
	reset_tap(0, 200);
	tnow = 2000; n = frame(b, 8, 100, 100); fifo_feed(&f.rx, &t, b, n, tnow, tap_emit_adapter);
	tnow = 2050; n = frame(b, -1, 100, 100); fifo_feed(&f.rx, &t, b, n, tnow, tap_emit_adapter);
	tap_tick(&TT, &REC, 2100);
	tnow = 2200; n = frame(b, 9, 100, 100); fifo_feed(&f.rx, &t, b, n, tnow, tap_emit_adapter);
	tnow = 2220; n = frame(b, 9, 150, 100); fifo_feed(&f.rx, &t, b, n, tnow, tap_emit_adapter);
	CHECK(abs_edges(bb, x, y, 8) == 3 && bb[2] == 1, "(control) tap-drag pressed via FIFO frames");
	tnow = 2240;
	if (fifo_hangup(&f.rx, &t)) tap_emit_adapter(&t, "FIFO writer gone");
	CHECK(abs_edges(bb, x, y, 8) == 4 && bb[3] == 0 && TT.clicks == 1, "writer hangup mid-drag: button released, no extra click");
	/* SYN_DROPPED resync of a short contact: abort, no click */
	reset_tap(0, 200);
	tnow = 3000; n = frame(b, 10, 300, 300); fifo_feed(&f.rx, &t, b, n, tnow, tap_emit_adapter);
	n = rec(b, EV_SYN, SYN_DROPPED, 0); n += rec(b + n, EV_SYN, SYN_REPORT, 0);
	tnow = 3050; fifo_feed(&f.rx, &t, b, n, tnow, tap_emit_adapter);
	CHECK(!t.down && abs_edges(bb, x, y, 8) == 0 && TT.aborts == 1, "SYN_DROPPED resync after 50 ms: no click");

	/* mode control record */
	decode_ok(EV_MSC, MSC_RAW, (int32_t)(FIFO_CTL_MAGIC | MODE_TABLET), 1, "MSC_RAW mode control (tablet)");
	decode_ok(EV_MSC, MSC_RAW, (int32_t)(FIFO_CTL_MAGIC | 0x77), 1, "MSC_RAW mode control (unknown mode)");
	decode_ok(EV_MSC, MSC_RAW, 1, 0, "MSC_RAW without the magic");
	decode_ok(EV_MSC, MSC_RAW, (int32_t)(FIFO_CTL_MAGIC | (20 << 8) | MODE_TABLET), 1, "MSC_RAW mode control with speed");
	CHECK(fifo_ctl_mode((int32_t)(FIFO_CTL_MAGIC | (20 << 8) | MODE_TABLET)) == MODE_TABLET, "mode read with a speed byte set");
	CHECK(fifo_ctl_gain((int32_t)(FIFO_CTL_MAGIC | (20 << 8) | MODE_MOUSE)) == 200, "speed byte 20 -> 200%%");
	CHECK(fifo_ctl_gain((int32_t)(FIFO_CTL_MAGIC | MODE_MOUSE)) == 0, "no speed byte -> 0 (helper default)");
	CHECK(fifo_ctl_gain((int32_t)(FIFO_CTL_MAGIC | (1 << 8))) == 30 && fifo_ctl_gain((int32_t)(FIFO_CTL_MAGIC | (255 << 8))) == 1000, "speed clamped to 30..1000%%");
	decode_ok(EV_MSC, MSC_RAW, (int32_t)0x4B550001, 0, "MSC_RAW with a wrong magic");
	CHECK(fifo_ctl_mode((int32_t)(FIFO_CTL_MAGIC | 1)) == MODE_TABLET && fifo_ctl_mode((int32_t)(FIFO_CTL_MAGIC | 2)) == MODE_MOUSE &&
	      fifo_ctl_mode((int32_t)(FIFO_CTL_MAGIC | 0x77)) == MODE_MOUSE && fifo_ctl_mode((int32_t)FIFO_CTL_MAGIC) == MODE_MOUSE,
	      "mode values: 1 tablet, 2 mousepad, unknown -> mousepad");
	fifo_ctl_hook = ctl_rec;
	memset(&f, 0, sizeof f); fifo_touch(&t); nframes = 0;
	n = rec(b, EV_MSC, MSC_RAW, (int32_t)(FIFO_CTL_MAGIC | MODE_TABLET)); n += rec(b + n, EV_SYN, SYN_REPORT, 0);
	n += frame(b + n, 3, 40, 50);
	ctl_mode_seen = 0;
	fifo_feed(&f.rx, &t, b, n, 100, on_frame);
	CHECK(ctl_mode_seen == MODE_TABLET && f.rx.ctl == 1 && f.rx.bad == 0 && nframes == 1 && t.down && t.raw_x == 40,
	      "control frame: hook called (tablet), not garbage, the next frame applies");
	fifo_ctl_hook = NULL;
	n = rec(b, EV_MSC, MSC_RAW, (int32_t)(FIFO_CTL_MAGIC | MODE_MOUSE)); n += rec(b + n, EV_SYN, SYN_REPORT, 0);
	fifo_feed(&f.rx, &t, b, n, 200, on_frame);
	CHECK(f.rx.bad == 0 && t.down, "control frame without a hook (legacy run): harmless no-op, pen state kept");
}

/* the ep1 side with --tap-click: real AIO on a temp file, a "slow host" =
 * no reaping while the gestures happen */
static int sent_n;
static uint8_t sent[64][REPORT_MAX];
static void drain_host(int fd)
{
	struct pollfd p;
	int guard = 0;
	p.fd = A.efd; p.events = POLLIN;
	ep1_try_send();
	while ((A.inflight || ep1_has_work()) && guard++ < 200) {
		if (A.inflight) {
			poll(&p, 1, 2000);
			ep1_reap();
			if (sent_n < 64 && pread(fd, sent[sent_n], REPORT_MAX, 0) > 0) sent_n++;
		}
		A.resend_after = 0;
		ep1_try_send();
	}
}
static void queue_tests(void)
{
	char path[] = "/tmp/kusbtab-logic-q.XXXXXX";
	int fd, i, presses, releases, ok, firstpress = -1, s;

	fd = mkstemp(path);
	memset(&A, 0, sizeof A);
	A.ep1 = fd;
	A.efd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
	if (fd < 0 || A.efd < 0 || sys_io_setup(4, &A.ctx) < 0) {
		printf("SKIP AIO queue run (io_setup: %s)\n", strerror(errno));
		if (fd >= 0) { close(fd); unlink(path); }
		return;
	}
	A.enabled = 1; A.tap_click = 1; A.mode = MODE_TABLET;
	tap_init(&A.tap, 0, 200);
	make_report(A.report, 0, 0, 0);

	/* slow host: a report is in flight while a whole double tap happens */
	A.pending = 1; ep1_try_send();
	CHECK(A.inflight, "first report in flight");
	tap_frame(&A.tap, &run_out, 1, 100, 100, SX(100), SY(100), 0, NULL);
	tap_frame(&A.tap, &run_out, 0, 100, 100, SX(100), SY(100), 80, NULL);
	tap_tick(&A.tap, &run_out, 130);
	tap_frame(&A.tap, &run_out, 1, 110, 100, SX(110), SY(100), 250, NULL);
	tap_frame(&A.tap, &run_out, 0, 110, 100, SX(110), SY(100), 320, NULL);
	tap_tick(&A.tap, &run_out, 370);
	CHECK(A.eq.n == 4, "4 edges queued behind the stuck report (%d)", A.eq.n);
	sent_n = 0;
	drain_host(fd);
	presses = releases = 0; ok = 1;
	for (i = 0; i < sent_n; i++) {
		if (sent[i][0] != REPORT_ID_ABS) ok = 0;
		if (i && report_btn(sent[i]) != report_btn(sent[i - 1])) {
			if (report_btn(sent[i])) { presses++; if (firstpress < 0) firstpress = i; }
			else releases++;
		}
	}
	CHECK(presses == 2 && releases == 2 && ok, "slow host: both clicks of the double tap reached the host in order (%d presses, %d releases, %d reports)",
	      presses, releases, sent_n);
	CHECK(firstpress > 0 && (sent[firstpress][2] | sent[firstpress][3] << 8) == SX(100) &&
	      (sent[sent_n - 2][2] | sent[sent_n - 2][3] << 8) == SX(100), "both presses at the first tap's x");
	CHECK(report_btn(sent[sent_n - 1]) == 0 && A.host_btn[REPORT_ID_ABS] == 0, "host ends with the button up");

	/* a cancelled press is sent again BEFORE its release */
	{
		uint8_t press[REPORT_MAX], rel[REPORT_MAX];
		make_report(press, 1, 5, 5); make_report(rel, 0, 5, 5);
		A.eq.n = 0; A.pending = 0;
		memcpy(A.inflight_buf, press, REPORT_MAX); A.inflight = 1;
		eq_push(&A.eq, rel);
		ep1_finished(-ECONNRESET);
		CHECK(A.eq.n == 2 && memcmp(A.eq.r[A.eq.head], press, REPORT_LEN) == 0, "cancelled press: back at the queue front, before its release");
		sent_n = 0; drain_host(fd);
		CHECK(sent_n >= 2 && report_btn(sent[0]) == 1 && report_btn(sent[1]) == 0, "then press, release");
		/* a cancelled report with the button the host already has: not requeued */
		make_report(A.report, 0, 9, 9);
		memcpy(A.inflight_buf, A.report, REPORT_MAX); A.inflight = 1;
		ep1_finished(-ECONNRESET);
		CHECK(A.eq.n == 0 && A.pending == 1, "cancelled position report: only the latest state is resent");
		sent_n = 0; drain_host(fd);
	}

	/* overflow: 20 clicks with no host at all -> queue emptied, latest state resent */
	A.inflight = 1; memcpy(A.inflight_buf, A.report, REPORT_MAX);   /* stuck */
	A.host_btn[REPORT_ID_ABS] = 0;
	for (i = 0; i < 20; i++) {
		run_abs(1, 1000 + i, 1000, NULL);
		run_abs(0, 1000 + i, 1000, NULL);
	}
	run_abs(1, 2000, 2000, NULL);                       /* finger pressed at the end */
	CHECK(A.eq.overflows >= 1 && A.eq.n < EQ_MAX, "overflow: queue bounded (%d queued, %u overflows)", A.eq.n, A.eq.overflows);
	run_abs(0, 2000, 2000, NULL);                       /* ... and released */
	A.inflight = 0;
	sent_n = 0; drain_host(fd);
	CHECK(sent_n > 0 && report_btn(sent[sent_n - 1]) == 0 && A.host_btn[REPORT_ID_ABS] == 0, "overflow: the host still ends with the button UP");

	/* Mousepad, slow host: motion is SUMMED, edges keep their order */
	A.mode = MODE_MOUSE; A.eq.n = 0; A.pending = 0;
	A.inflight = 0;
	A.rel_force = 1; ep1_try_send();                    /* in flight */
	for (i = 0; i < 5; i++) run_rel_move(10, -3);
	CHECK(A.acc_dx == 50 && A.acc_dy == -15, "5 moves while in flight: summed to (50,-15)");
	run_rel_btn(1, NULL);                               /* drag starts */
	run_rel_move(7, 0); run_rel_move(8, 0);
	run_rel_btn(0, NULL);
	run_rel_move(1, 1);
	sent_n = 0; drain_host(fd);
	ok = sent_n >= 5;
	/* skip the first (the zero report in flight) */
	CHECK(ok && sent[1][0] == REPORT_ID_REL && rel_dx(sent[1]) == 50 && rel_dy(sent[1]) == -15 && report_btn(sent[1]) == 0,
	      "relative: summed motion first (50,-15), button up");
	CHECK(ok && report_btn(sent[2]) == 1 && rel_dx(sent[2]) == 0 && rel_dx(sent[3]) == 15 && report_btn(sent[3]) == 1 &&
	      report_btn(sent[4]) == 0 && rel_dx(sent[4]) == 0, "relative: press, motion 15 with button down, release");
	s = 0; for (i = 1; i < sent_n; i++) s += rel_dx(sent[i]);
	CHECK(s == 66 && A.acc_dx == 0, "relative: no motion lost (sum %d == 66)", s);
	/* a cancelled relative motion report is added back */
	{
		uint8_t m[REPORT_MAX];
		make_rel_report(m, 0, 7, -2);
		memcpy(A.inflight_buf, m, REPORT_MAX); A.inflight = 1;
		A.host_btn[REPORT_ID_REL] = 0;
		ep1_finished(-ECONNRESET);
		CHECK(A.acc_dx == 7 && A.acc_dy == -2 && A.eq.n == 0 && !A.pending, "cancelled relative motion: added back to the sum, no absolute resend");
		sent_n = 0; drain_host(fd);
		CHECK(sent_n == 1 && rel_dx(sent[0]) == 7, "and sent again");
	}
	/* huge motion is clamped per report, the rest follows */
	run_rel_move(40000, 0);
	sent_n = 0; drain_host(fd);
	CHECK(sent_n == 2 && rel_dx(sent[0]) == 32767 && rel_dx(sent[1]) == 40000 - 32767, "motion > 32767: split over reports, nothing lost");
	/* ENABLE/RESUME in Mousepad: never an absolute report */
	A.pending = 0; ep1_resend_current();
	CHECK(A.rel_force == 1 && A.pending == 0, "resend in Mousepad: relative, not absolute");
	A.mode = MODE_TABLET; A.rel_force = 0; ep1_resend_current();
	CHECK(A.pending == 1 && A.rel_force == 0, "resend in Tablet: absolute");

	close(A.efd); close(fd); unlink(path);
	memset(&A, 0, sizeof A);
}

/* ===================== Pen mode (round 10; hover pen round 11) ========= */

/* 'P' records: is every state change legal, and do the edges carry the
 * last position? States: 0, IN, IN|TIP, IN|BAR, IN|BAR|TIP. Moves only in
 * IN and IN|TIP. Returns 1 if fine; *final = last pen state. */
static int pen_seq_ok(int from, int *final)
{
	int i, cur = 0, lx = -1, ly = -1, ok = 1;
	const int IN = PEN_INRANGE, TIP = PEN_TIP, BAR = PEN_BARREL;
	for (i = from; i < nr; i++) {
		int f, same;
		if (R[i].k != 'P') continue;
		f = R[i].btn;
		same = R[i].x == lx && R[i].y == ly;
		if (f == cur) {                          /* a move */
			if (f != IN && f != (IN | TIP)) ok = 0;
		} else if (cur == 0) {
			if (f != IN) ok = 0;             /* never straight to the tip */
		} else if (cur == IN) {
			if (!same || (f != 0 && f != (IN | TIP) && f != (IN | BAR))) ok = 0;
		} else if (cur == (IN | TIP)) {
			if (!same || f != IN) ok = 0;
		} else if (cur == (IN | BAR)) {
			if (!same || (f != (IN | BAR | TIP) && f != IN)) ok = 0;
		} else if (cur == (IN | BAR | TIP)) {
			if (!same || (f != (IN | BAR) && f != IN)) ok = 0;
		} else {
			ok = 0;
		}
		cur = f; lx = R[i].x; ly = R[i].y;
	}
	*final = cur;
	return ok;
}

/* one frame with an ink level */
static void tfi(int down, int x, int y, int ink, int64_t t) { tap_frame_ink(&TT, &REC, down, x, y, SX(x), SY(y), ink, t, NULL); }
static int count_flags(int from, int flags) { int i, n = 0; for (i = from; i < nr; i++) n += R[i].k == 'P' && R[i].btn == flags; return n; }

static void pen_tests(void)
{
	int fin, i, j0;
	unsigned seed = 12345;
	const int IN = PEN_INRANGE, TIP = PEN_TIP, BAR = PEN_BARREL;

	CHECK(fifo_ctl_mode((int32_t)(FIFO_CTL_MAGIC | MODE_PEN)) == MODE_PEN &&
	      fifo_ctl_mode((int32_t)(FIFO_CTL_MAGIC | (15 << 8) | MODE_PEN)) == MODE_PEN &&
	      fifo_ctl_mode((int32_t)(FIFO_CTL_MAGIC | 4)) == MODE_MOUSE && !strcmp(mode_name(MODE_PEN), "pen"),
	      "control value m = 3 is Pen (also with a speed byte); m = 4 is still Mousepad");
	{
		uint8_t b[64];
		struct input_event e;
		struct touch t;
		struct fifo_rx rx;
		int n;
		memset(&t, 0, sizeof t); memset(&rx, 0, sizeof rx);
		n = rec(b, EV_MSC, MSC_RAW, (int32_t)(FIFO_CTL_MAGIC | MODE_PEN));
		CHECK(fifo_decode(b, &e) == 0, "the Pen control record is on the FIFO whitelist");
		n += rec(b + n, EV_SYN, SYN_REPORT, 0);
		fifo_feed(&rx, &t, b, (size_t)n, 0, NULL);
		CHECK(rx.bad == 0 && rx.ctl == 1, "Pen control frame accepted (no resync)");
	}

	/* round 11: a finger slides = HOVER (in range, tip up), no tip */
	reset_tap(0, 200);
	tap_set_pmode(&TT, &REC, MODE_PEN);
	CHECK(TT.pen == 1 && TT.rel == 0, "Pen mode set");
	nr = 0;
	tfi(1, 100, 100, 0, 0);
	CHECK(nr == 1 && R[0].k == 'P' && R[0].btn == IN && R[0].x == SX(100) && R[0].y == SY(100),
	      "hover pen: contact = IN RANGE at the landing point, tip up");
	tfi(1, 110, 120, 0, 12); tfi(1, 200, 220, 0, 300);
	CHECK(nr == 3 && R[1].btn == IN && R[2].btn == IN && R[2].x == SX(200), "slide: hover moves, tip stays up");
	tfi(1, 200, 220, 0, 350);
	CHECK(nr == 3, "keepalive at the same spot: nothing new");
	tfi(0, 205, 225, 0, 400);
	CHECK(nr == 5 && R[3].btn == IN && R[3].x == SX(205) && R[4].btn == 0 && R[4].x == SX(205),
	      "lift after a slide: last position, then OUT OF RANGE there; no tip at all");
	CHECK(count_flags(0, IN | TIP) == 0 && TT.clicks == 0 && tap_due(&TT) == -1 && pen_seq_ok(0, &fin) && fin == 0,
	      "slide: no tip, no click, no timer, legal, ends out of range");
	CHECK(count_k('A') == 0 && count_k('B') == 0 && count_k('M') == 0, "Pen: no mouse reports");

	/* quick tap = pen tap: tip down at the last hover point on lift, up 50 ms later, then out */
	nr = 0;
	tfi(1, 300, 300, 0, 1000); tfi(1, 305, 302, 0, 1030); tfi(0, 306, 303, 0, 1080);
	CHECK(TT.pflags == (IN | TIP) && R[nr - 1].why && !strcmp(R[nr - 1].why, "pen tap: tip down") &&
	      R[nr - 1].x == SX(305) && tap_due(&TT) == 1130, "quick tap: tip down on lift at the last hover position, release due +50 ms");
	tap_tick(&TT, &REC, 1129);
	CHECK(TT.pflags == (IN | TIP), "tap: tip still down at +49 ms");
	tap_tick(&TT, &REC, 1130);
	CHECK(TT.pflags == 0 && R[nr - 2].btn == IN && R[nr - 1].btn == 0 && pen_seq_ok(0, &fin) && fin == 0 && TT.clicks == 1,
	      "tap: tip up, then out of range at +50 ms (1 click)");
	/* tap limits: 250 ms or 25 units = no tap */
	nr = 0;
	tfi(1, 300, 300, 0, 2000); tfi(0, 300, 300, 0, 2250);
	CHECK(count_flags(0, IN | TIP) == 0 && TT.pflags == 0, "250 ms contact: no pen tap");
	nr = 0;
	tfi(1, 300, 300, 0, 3000); tfi(1, 315, 320, 0, 3050); tfi(0, 300, 300, 0, 3100);
	CHECK(count_flags(0, IN | TIP) == 0, "moved 25 units and came back: no pen tap");
	/* a new contact during the tap's hold ends the hold first */
	nr = 0;
	tfi(1, 400, 400, 0, 4000); tfi(0, 400, 400, 0, 4050);
	tfi(1, 600, 600, 0, 4070);
	CHECK(TT.pflags == IN && R[nr - 1].x == SX(600) && tap_due(&TT) == -1 && pen_seq_ok(0, &fin),
	      "new contact during a tap hold: tip up first, then hover at the new point");
	tfi(0, 600, 600, 0, 4500);

	/* ink (DRAW active): tip down while the finger is down */
	nr = 0;
	tfi(1, 100, 100, 1, 5000);
	CHECK(nr == 2 && R[0].btn == IN && R[1].btn == (IN | TIP) && R[1].x == SX(100), "ink at landing: IN RANGE, then TIP DOWN at the landing point");
	tfi(1, 120, 100, 1, 5020); tfi(1, 140, 100, 1, 5040);
	CHECK(TT.pflags == (IN | TIP) && R[nr - 1].btn == (IN | TIP) && R[nr - 1].x == SX(140), "ink: tip-down moves");
	tfi(1, 150, 100, 0, 5060);                     /* DRAW released mid-contact */
	CHECK(R[nr - 2].btn == (IN | TIP) && R[nr - 2].x == SX(150) && R[nr - 1].btn == IN && R[nr - 1].x == SX(150) &&
	      TT.strokes >= 1, "DRAW released: the move goes out with the tip, then TIP UP there; still hovering");
	tfi(1, 170, 100, 0, 5080);
	CHECK(R[nr - 1].btn == IN && R[nr - 1].x == SX(170), "then hover again");
	tfi(1, 170, 110, 1, 5100);                     /* DRAW pressed again */
	CHECK(R[nr - 2].btn == IN && R[nr - 2].y == SY(110) && R[nr - 1].btn == (IN | TIP) && R[nr - 1].y == SY(110),
	      "DRAW pressed mid-contact: hover move there, then TIP DOWN at the same point");
	tfi(0, 175, 112, 1, 5120);
	CHECK(TT.pflags == 0 && pen_seq_ok(0, &fin) && fin == 0 && tap_due(&TT) == -1 && count_flags(0, IN | TIP) >= 2,
	      "lift with ink: last tip move, tip up, out; legal; no tap after ink");
	/* a short contact with ink is never also a pen tap */
	nr = 0;
	tfi(1, 500, 500, 1, 6000); tfi(0, 500, 500, 1, 6040);
	CHECK(tap_due(&TT) == -1 && TT.pflags == 0 && count_flags(0, IN | TIP) == 1, "short ink contact: one tip down/up, no extra tap");
	/* ink while no finger: nothing at all */
	nr = 0;
	tfi(0, 500, 500, 1, 7000); tfi(0, 500, 500, 0, 7050);
	CHECK(nr == 0, "DRAW without a pad finger: nothing sent");

	/* barrel click (Right): hover, then right click at the hover point */
	nr = 0;
	tfi(1, 700, 700, 0, 8000);
	CHECK(tap_cmd(&TT, &REC, CTL_BARREL, 8010) == 1, "barrel while hovering: accepted");
	CHECK(R[nr - 2].btn == (IN | BAR) && R[nr - 1].btn == (IN | BAR | TIP) && R[nr - 1].x == SX(700) && tap_due(&TT) == 8060,
	      "barrel: BARREL, then BARREL+TIP at the hover point, release due +50 ms");
	tfi(1, 720, 700, 0, 8030);
	CHECK(R[nr - 1].btn == (IN | BAR | TIP), "barrel hold: hover moves held back");
	tap_tick(&TT, &REC, 8060);
	CHECK(R[nr - 3].btn == (IN | BAR) && R[nr - 2].btn == IN && R[nr - 1].btn == IN && R[nr - 1].x == SX(720) && TT.pflags == IN,
	      "barrel release: tip up, barrel up, then the held hover move; still in range (finger down)");
	tfi(0, 720, 700, 0, 8100);
	CHECK(pen_seq_ok(0, &fin) && fin == 0, "barrel with a finger: legal, ends out of range");
	/* barrel with no finger on the pad: in range at the last point, click, out */
	nr = 0;
	CHECK(tap_cmd(&TT, &REC, CTL_BARREL, 9000) == 1 && R[0].btn == IN && R[0].x == SX(720), "barrel, no finger: IN RANGE at the last position first");
	tap_tick(&TT, &REC, 9050);
	CHECK(TT.pflags == 0 && pen_seq_ok(0, &fin) && fin == 0 && TT.bclicks == 2, "barrel, no finger: ends out of range");
	/* barrel while inking: ignored */
	tfi(1, 100, 100, 1, 9500);
	j0 = nr;
	CHECK(tap_cmd(&TT, &REC, CTL_BARREL, 9510) == 0 && nr == j0, "barrel while the tip is down for ink: ignored");
	CHECK(tap_cmd(&TT, &REC, CTL_CLICK, 9510) == 0 && nr == j0, "Left click command in Pen: ignored");
	tfi(0, 100, 100, 1, 9520);
	/* abort during a barrel hold: tip and barrel released, out */
	nr = 0;
	tap_cmd(&TT, &REC, CTL_BARREL, 9600);
	tabort(100, 100, 9610, "FIFO writer gone");
	CHECK(TT.pflags == 0 && tap_due(&TT) == -1 && pen_seq_ok(0, &fin) && fin == 0, "abort during a barrel click: released, out of range, no timer");
	/* a barrel before any position: the middle of the screen */
	reset_tap(0, 200);
	tap_set_pmode(&TT, &REC, MODE_PEN);
	nr = 0;
	tap_cmd(&TT, &REC, CTL_BARREL, 0);
	CHECK(R[0].x == HID_MAX / 2 && R[0].y == HID_MAX / 2, "barrel before any touch: at the middle");
	tap_tick(&TT, &REC, 100);

	/* aborts: never a stuck tip (ink stroke) */
	{
		static const char *whys[] = { "silence watchdog", "FIFO writer gone", "FIFO garbage/misaligned: pen up, resync",
					      "stale partial FIFO record dropped: pen up", "touch state resync" };
		for (i = 0; i < 5; i++) {
			unsigned a0 = TT.aborts;
			nr = 0;
			tfi(1, 500, 500, 1, 0); tfi(1, 520, 530, 1, 10);
			tabort(520, 530, 20, whys[i]);
			CHECK(nr == 5 && R[3].btn == IN && R[3].x == SX(520) && R[4].btn == 0 && R[3].why == whys[i] &&
			      TT.pflags == 0 && TT.aborts == a0 + 1 && TT.ink == 0 && pen_seq_ok(0, &fin),
			      "abort '%s' while inking: tip up, out of range, ink cleared, counted", whys[i]);
		}
		nr = 0;
		tfi(1, 500, 500, 0, 100);
		tabort(500, 500, 110, "silence watchdog");
		CHECK(nr == 2 && R[1].btn == 0, "abort while hovering: out of range");
		nr = 0;
		tabort(0, 0, 130, "silence watchdog");
		CHECK(nr == 0, "abort while out of range: nothing sent");
	}

	/* mode changes release the OLD mode first, in every direction */
	nr = 0;
	tfi(1, 200, 200, 1, 0);
	tap_set_pmode(&TT, &REC, MODE_TABLET);
	CHECK(nr == 4 && R[2].btn == IN && R[3].btn == 0 && TT.pen == 0 && TT.rel == 0 && TT.pflags == 0,
	      "Pen -> Tablet with the tip down: tip up, out of range, then Tablet");
	nr = 0;
	tf(1, 100, 100, 100); tf(0, 100, 100, 150); tap_tick(&TT, &REC, 200);
	CHECK(count_k('P') == 0 && TT.clicks >= 1, "Tablet after Pen: taps click again (tap logic back)");
	/* Tablet mid-drag -> Pen: the absolute button is released first */
	reset_tap(0, 200);
	tf(1, 100, 100, 0); tf(0, 100, 100, 60); tap_tick(&TT, &REC, 110);
	tf(1, 100, 100, 200); tf(1, 140, 100, 220);           /* tap-drag: button down */
	CHECK(TT.btn == 1, "tablet tap-drag holds the button");
	j0 = nr;
	tap_set_pmode(&TT, &REC, MODE_PEN);
	CHECK(TT.btn == 0 && TT.pen == 1 && nr > j0 && R[nr - 1].k == 'A' && R[nr - 1].btn == 0,
	      "Tablet -> Pen mid-drag: absolute button released before Pen");
	/* Mousepad mid-drag -> Pen -> Mousepad */
	reset_tap(1, 200);
	tf(1, 100, 100, 0); tf(0, 100, 100, 60); tap_tick(&TT, &REC, 110);
	tf(1, 100, 100, 200); tf(1, 160, 100, 220);
	CHECK(TT.btn == 1, "mousepad tap-drag holds the button");
	tap_set_pmode(&TT, &REC, MODE_PEN);
	CHECK(TT.btn == 0 && R[nr - 1].k == 'B' && R[nr - 1].btn == 0, "Mousepad -> Pen mid-drag: relative button released");
	nr = 0;
	tfi(1, 300, 300, 1, 300);
	tap_set_pmode(&TT, &REC, MODE_MOUSE);
	CHECK(TT.rel == 1 && TT.pen == 0 && TT.pflags == 0 && pen_seq_ok(0, &fin) && fin == 0, "Pen -> Mousepad with the tip down: pen lifted");
	tap_set_pmode(&TT, &REC, MODE_MOUSE);
	CHECK(TT.rel == 1, "same mode again: no-op");
	/* round 11: the plugin's stop = the same mode record, then the lift:
	 * a short touch cut off that way is never a click / pen tap */
	reset_tap(1, 200);
	tap_set_pmode(&TT, &REC, MODE_MOUSE);
	nr = 0;
	tf(1, 300, 300, 1000);
	tap_set_pmode(&TT, &REC, MODE_MOUSE);
	tf(0, 300, 300, 1060); tap_tick(&TT, &REC, 1200);
	CHECK(nr == 0 && TT.btn == 0 && tap_due(&TT) == -1, "Mousepad: same-mode record mid-tap, then lift: no click");
	reset_tap(0, 200);
	tap_set_pmode(&TT, &REC, MODE_PEN);
	nr = 0;
	tfi(1, 300, 300, 0, 2000);
	tap_set_pmode(&TT, &REC, MODE_PEN);
	tfi(0, 300, 300, 0, 2060); tap_tick(&TT, &REC, 2200);
	CHECK(count_flags(0, TIP | IN) == 0 && TT.pflags == 0 && pen_seq_ok(0, &fin) && fin == 0 && TT.pen == 1,
	      "Pen: same-mode record mid-hover, then lift: out of range, no pen tap");
	nr = 0;
	tfi(1, 300, 300, 1, 2300);
	tap_set_pmode(&TT, &REC, MODE_PEN);
	CHECK(TT.pflags == 0 && TT.ink == 0 && pen_seq_ok(0, &fin) && fin == 0, "Pen: same-mode record while drawing: tip up, out of range");
	tfi(0, 300, 300, 0, 2350);
	tap_set_pmode(&TT, &REC, MODE_MOUSE);
	/* the round-8 interface still switches Tablet/Mousepad, and leaves Pen */
	tap_set_pmode(&TT, &REC, MODE_PEN);
	tap_set_mode(&TT, &REC, 0);
	CHECK(TT.pen == 0 && TT.rel == 0, "tap_set_mode(rel 0) from Pen: Tablet");

	/* fuzz: random downs, moves, lifts, ink toggles, barrel/click commands,
	 * ticks, aborts and mode changes; the pen sequence is always legal,
	 * the tip is only ever down with ink, a tap or a barrel click, and every
	 * run ends out of range with no mouse button held */
	{
		int bad = 0, k, x = 600, y = 800, down = 0, ink = 0, mode = MODE_PEN;
		int64_t t = 0;
		reset_tap(0, 200);
		tap_set_pmode(&TT, &REC, MODE_PEN);
		for (k = 0; k < 40000; k++) {
			unsigned r;
			seed = seed * 1103515245u + 12345u;
			r = (seed >> 16) % 100;
			t += 7;
			if (nr > 400) {                  /* keep the recorder small */
				if (!pen_seq_ok(0, &fin)) bad++;
				tabort(x, y, t, "fuzz checkpoint");
				tap_tick(&TT, &REC, t + 100);
				if (TT.pflags || TT.btn) bad++;
				nr = 0;
				down = 0; ink = 0;
				continue;
			}
			if (r < 45) { x = (x + (int)(seed % 21) - 10 + 1236) % 1236; y = (y + (int)(seed % 17) - 8 + 1648) % 1648; tfi(down = 1, x, y, ink, t); }
			else if (r < 60) { tfi(down = 0, x, y, ink, t); }
			else if (r < 68) { ink = !ink; tfi(down, x, y, ink, t); }
			else if (r < 72) { tap_cmd(&TT, &REC, CTL_BARREL, t); }
			else if (r < 76) { tap_cmd(&TT, &REC, CTL_CLICK, t); }
			else if (r < 82) { tabort(x, y, t, "fuzz abort"); down = 0; }
			else if (r < 85) { mode = 1 + (int)(seed % 3); tap_set_pmode(&TT, &REC, mode); down = 0; }
			else tap_tick(&TT, &REC, t);
			/* the tip is never down without ink/tap/barrel: with no
			 * finger and no click hold, the pen is up */
			if (TT.pen && !TT.fdown && !TT.up_pending && TT.pflags) bad++;
			if (TT.pen && (TT.pflags & PEN_TIP) && !TT.up_pending && !TT.ink) bad++;
			if (!TT.pen && TT.btn && !TT.fdown && !TT.up_pending) bad++;
		}
		tap_set_pmode(&TT, &REC, MODE_PEN);
		tabort(x, y, t + 10, "fuzz end");
		if (!pen_seq_ok(0, &fin)) bad++;
		CHECK(bad == 0 && TT.pflags == 0, "fuzz (40000 steps, all modes, ink, barrel, click): pen sequences legal, tip only with ink/tap/barrel, never held without a finger, ends out of range (%d bad)", bad);
	}
}

/* ===================== round 11: DRAW (ink), Left, Right, ranges ======= */

static int last_ink, cmd_log[16], cmd_n, cmd_at_frames[16];
static void on_frame_ink(struct touch *t, const char *why)
{
	on_frame(t, why);
	last_ink = t->ink;
}
static void on_cmd(int cmd) { if (cmd_n < 16) { cmd_at_frames[cmd_n] = nframes; cmd_log[cmd_n++] = cmd; } }
static size_t ctl(uint8_t *b, int mm, int ss) { return rec(b, EV_MSC, MSC_RAW, (int32_t)(FIFO_CTL_MAGIC | (unsigned)(ss << 8) | (unsigned)mm)); }

/* review D1 (round 11): the plugin's stop goes through the real FIFO path:
 * [mode record, SYN] then the lift frame (no ink record). Before the fix,
 * the mode frame's SYN read as ink 1 -> 0 with the finger still down, so the
 * tap layer saw a NEW contact and the lift became a click / pen tap. */
static int64_t e2e_now;
static void e2e_frame(struct touch *t, const char *why)
{
	int hx, hy;
	touch_scaled(t, &hx, &hy);
	tap_frame_ink(&TT, &REC, t->down, t->raw_x, t->raw_y, hx, hy, t->ink, e2e_now, why);
}
static void e2e_mode(int m) { tap_set_pmode(&TT, &REC, m); }
static void e2e_send(struct fifo_rx *rx, struct touch *t, const uint8_t *b, size_t n, int64_t now)
{
	e2e_now = now;
	fifo_feed(rx, t, b, n, now, e2e_frame);
	fifo_drained(rx);
	tap_tick(&TT, &REC, now);
}
static void r11_stop_e2e_tests(void)
{
	struct fifo_rx rx;
	struct touch t;
	uint8_t b[256];
	size_t n;
	int mode, ink, i, fin, held;
	const int IN = PEN_INRANGE, TIP = PEN_TIP;
	void (*old)(int) = fifo_ctl_hook;
	fifo_ctl_hook = e2e_mode;
	for (mode = MODE_TABLET; mode <= MODE_PEN; mode++) {
		for (ink = 0; ink <= 1; ink++) {
			for (held = 0; held <= 1; held++) {
				int a0, clicks = 0, tips = 0;
				fresh(&rx, &t);
				reset_tap(mode == MODE_MOUSE, 100);
				n = ctl(b, mode, 10); n += rec(b + n, EV_SYN, SYN_REPORT, 0);
				e2e_send(&rx, &t, b, n, 1000);
				/* a touch: with DRAW (ink) or not, short (60 ms) or held (400 ms) */
				for (i = 0; i <= (held ? 8 : 1); i++) {
					n = 0;
					if (ink) n += ctl(b, CTL_INK_ON, 0);
					n += frame(b + n, 7, 500 + (held ? i : 0), 600);
					e2e_send(&rx, &t, b, n, 1100 + 50 * i);
				}
				a0 = nr;
				/* stop(): mode frame, then the lift frame without ink */
				n = ctl(b, mode, 10); n += rec(b + n, EV_SYN, SYN_REPORT, 0);
				e2e_send(&rx, &t, b, n, 1600);
				n = frame(b, -1, 500, 600);
				e2e_send(&rx, &t, b, n, 1601);
				for (i = 0; i < 10; i++) e2e_send(&rx, &t, b, 0, 1700 + 100 * i);
				for (i = a0; i < nr; i++) {
					if ((R[i].k == 'A' || R[i].k == 'B') && R[i].btn) clicks++;
					if (R[i].k == 'P' && (R[i].btn & TIP)) tips++;
				}
				fin = (mode == MODE_PEN) ? TT.pflags : TT.btn;
				CHECK(clicks == 0 && tips == 0 && fin == 0 && tap_due(&TT) == -1 && t.down == 0 && t.ink == 0,
				      "FIFO stop (%s, %s, %s touch): mode frame + lift = no click, no pen tap, nothing held",
				      mode_name(mode), ink ? "DRAW on" : "no DRAW", held ? "held" : "short");
				if (mode == MODE_PEN && nr > 0)
					CHECK(R[nr - 1].k != 'P' || (R[nr - 1].btn & IN) == 0, "pen ends out of range (%s)", ink ? "DRAW" : "hover");
			}
		}
	}
	fifo_ctl_hook = old;
}

static void r11_fifo_tests(void)
{
	struct fifo_rx rx;
	struct touch t;
	uint8_t b[512];
	size_t n;

	CHECK(fifo_ctl_cmd((int32_t)(FIFO_CTL_MAGIC | CTL_INK_ON)) == CTL_INK_ON && fifo_ctl_cmd((int32_t)(FIFO_CTL_MAGIC | CTL_INK_OFF)) == CTL_INK_OFF &&
	      fifo_ctl_cmd((int32_t)(FIFO_CTL_MAGIC | CTL_CLICK)) == CTL_CLICK && fifo_ctl_cmd((int32_t)(FIFO_CTL_MAGIC | CTL_BARREL)) == CTL_BARREL &&
	      fifo_ctl_cmd((int32_t)(FIFO_CTL_MAGIC | 0x37)) == 0x37 && fifo_ctl_cmd((int32_t)(FIFO_CTL_MAGIC | 0x3f)) == 0x3f,
	      "control commands decoded: ink 0x10/0x11, click 0x20, barrel 0x21, ranges 0x30..0x3f");
	CHECK(fifo_ctl_cmd((int32_t)(FIFO_CTL_MAGIC | MODE_PEN)) == 0 && fifo_ctl_cmd((int32_t)(FIFO_CTL_MAGIC | 0x40)) == 0 &&
	      fifo_ctl_cmd((int32_t)(FIFO_CTL_MAGIC | 0x12)) == 0 && fifo_ctl_cmd((int32_t)(FIFO_CTL_MAGIC | 0x22)) == 0,
	      "mode values and unknown low bytes stay mode records (unknown = Mousepad, as before)");
	CHECK(fifo_ctl_range((int32_t)(FIFO_CTL_MAGIC | (0xC3 << 8) | 0x36)) == 0x6C3 && fifo_ctl_range((int32_t)(FIFO_CTL_MAGIC | (255 << 8) | 0x3f)) == 2047,
	      "range value = (mm & 7) << 8 | ss (max 2047)");

	/* ink is a per-frame level: on while frames carry it, off without */
	fresh(&rx, &t);
	n = ctl(b, CTL_INK_ON, 0); n += frame(b + n, 5, 100, 200);
	fifo_feed(&rx, &t, b, n, 0, on_frame_ink); fifo_drained(&rx);
	CHECK(nframes == 1 && last_down == 1 && last_ink == 1 && rx.bad == 0 && rx.cmds == 1 && rx.ctl == 0,
	      "ink record + frame (96 bytes): one frame, finger down, ink on, no resync");
	n = ctl(b, CTL_INK_ON, 0); n += frame(b + n, 5, 100, 200);
	fifo_feed(&rx, &t, b, n, 10, on_frame_ink); fifo_drained(&rx);
	CHECK(nframes == 2 && last_ink == 1, "repeat frame (keepalive): ink stays on");
	n = frame(b, 5, 100, 200);
	fifo_feed(&rx, &t, b, n, 20, on_frame_ink); fifo_drained(&rx);
	CHECK(nframes == 3 && last_ink == 0 && last_down == 1, "a frame without the ink record: ink off");
	n = ctl(b, CTL_INK_OFF, 0); n += frame(b + n, 5, 100, 200);
	fifo_feed(&rx, &t, b, n, 30, on_frame_ink); fifo_drained(&rx);
	CHECK(nframes == 4 && last_ink == 0, "explicit ink off: ink off");
	n = ctl(b, CTL_INK_ON, 0); n += frame(b + n, -1, 100, 200);
	fifo_feed(&rx, &t, b, n, 40, on_frame_ink); fifo_drained(&rx);
	CHECK(nframes == 5 && last_down == 0 && last_ink == 1, "ink with no finger: frame carries ink, finger up (helper ANDs them)");
	n = ctl(b, CTL_INK_OFF, 0); n += rec(b + n, EV_SYN, SYN_REPORT, 0);
	fifo_feed(&rx, &t, b, n, 50, on_frame_ink); fifo_drained(&rx);
	CHECK(nframes == 6 && last_ink == 0, "an ink change alone (no slot records) is a frame");
	/* a hangup / reset clears ink */
	fifo_hangup(&rx, &t);
	CHECK(t.ink == 0 && t.frame_ink == 0, "writer gone: ink cleared");
	/* ink record in a frame that is then cut: next frame without it = no ink */
	fresh(&rx, &t);
	n = ctl(b, CTL_INK_ON, 0);
	fifo_feed(&rx, &t, b, n, 0, on_frame_ink);
	fifo_reset(&rx, &t);
	n = frame(b, 7, 10, 10);
	fifo_feed(&rx, &t, b, n, 5, on_frame_ink); fifo_drained(&rx);
	CHECK(last_ink == 0 && last_down == 1, "an ink record lost to a reset does not carry into the next frame");

	/* click / barrel: in stream order, through the hook */
	fresh(&rx, &t);
	fifo_cmd_hook = on_cmd; cmd_n = 0;
	n = frame(b, 5, 100, 200); n += ctl(b + n, CTL_CLICK, 0); n += frame(b + n, 5, 110, 200); n += ctl(b + n, CTL_BARREL, 0);
	fifo_feed(&rx, &t, b, n, 0, on_frame_ink); fifo_drained(&rx);
	CHECK(cmd_n == 2 && cmd_log[0] == CTL_CLICK && cmd_at_frames[0] == 1 && cmd_log[1] == CTL_BARREL && cmd_at_frames[1] == 2 &&
	      rx.bad == 0 && rx.ctl == 0, "click and barrel reach the hook in stream order; not mode records");
	fifo_cmd_hook = NULL;

	/* ranges: area-relative coordinates map to 0..32767; a mode record and a hangup restore the default */
	fresh(&rx, &t);
	rx.def_xmax = DEFAULT_RANGE_X; rx.def_ymax = DEFAULT_RANGE_Y;
	n = ctl(b, MODE_PEN, 10); n += ctl(b + n, CTL_RANGE_X | (1647 >> 8), 1647 & 255); n += ctl(b + n, CTL_RANGE_Y | (926 >> 8), 926 & 255);
	fifo_feed(&rx, &t, b, n, 0, on_frame_ink);
	CHECK(t.ax.max == 1647 && t.ay.max == 926 && rx.ctl == 1 && rx.cmds == 2, "mode + range X 1647 + range Y 926 (landscape 16:9 pen area)");
	CHECK(scale(0, t.ax) == 0 && scale(1647, t.ax) == HID_MAX && scale(926, t.ay) == HID_MAX && scale(463, t.ay) == (463 * HID_MAX) / 926,
	      "area corners map to 0 and 32767");
	n = ctl(b, CTL_RANGE_X, 5);
	fifo_feed(&rx, &t, b, n, 0, on_frame_ink);
	CHECK(t.ax.max == 1647, "range below %d ignored", RANGE_MIN);
	n = ctl(b, MODE_MOUSE, 10);
	fifo_feed(&rx, &t, b, n, 0, on_frame_ink);
	CHECK(t.ax.max == DEFAULT_RANGE_X && t.ay.max == DEFAULT_RANGE_Y, "a mode record restores the default range");
	n = ctl(b, CTL_RANGE_X, 200);
	fifo_feed(&rx, &t, b, n, 0, on_frame_ink);
	fifo_hangup(&rx, &t);
	CHECK(t.ax.max == DEFAULT_RANGE_X, "writer gone: default range again");
	{
		struct input_event e;
		rec(b, EV_MSC, MSC_RAW, (int32_t)(FIFO_CTL_MAGIC | CTL_INK_ON));
		CHECK(fifo_decode(b, &e) == 0, "ink record is on the FIFO whitelist");
		rec(b, EV_MSC, MSC_RAW, (int32_t)(0x4B550000u | CTL_INK_ON));
		CHECK(fifo_decode(b, &e) != 0, "wrong magic still rejected");
	}
}

/* DRAW / Left in the mouse modes */
static void r11_mouse_tests(void)
{
	int k, x, y, bad;
	unsigned seed = 777;
	int64_t t;

	/* Mousepad: ink at landing = button down at once, moves drag, lift = up */
	reset_tap(1, 100);
	tfi(1, 100, 100, 1, 0);
	CHECK(TT.btn == 1 && TT.state == TAP_INK && R[nr - 1].k == 'B' && R[nr - 1].btn == 1, "Mousepad: contact with DRAW: button down at once");
	tfi(1, 130, 100, 1, 20); tfi(1, 160, 100, 1, 40);
	CHECK(count_k('M') >= 1 && TT.btn == 1, "ink: moves with the button held (drawing)");
	tfi(0, 160, 100, 1, 60);
	CHECK(TT.btn == 0 && R[nr - 1].k == 'B' && R[nr - 1].btn == 0 && TT.clicks == 0 && tap_due(&TT) == -1, "lift: button up; never a click");
	/* DRAW pressed / released mid-contact */
	nr = 0;
	tfi(1, 100, 100, 0, 1000); tfi(1, 130, 100, 0, 1030);
	CHECK(TT.btn == 0 && count_k('M') >= 1, "slide without DRAW: moves, no button");
	tfi(1, 140, 100, 1, 1060);
	CHECK(TT.btn == 1 && TT.state == TAP_INK, "DRAW pressed mid-slide: button down");
	tfi(1, 150, 100, 0, 1090);
	CHECK(TT.btn == 0 && TT.state == TAP_MOVE, "DRAW released mid-slide: button up, still moving");
	tfi(0, 150, 100, 0, 1120);
	CHECK(TT.btn == 0 && TT.clicks == 0, "lift: no click");
	/* DRAW pressed while still a tap candidate: held motion is flushed first */
	nr = 0;
	tfi(1, 100, 100, 0, 2000); tfi(1, 105, 100, 0, 2010);
	tfi(1, 106, 100, 1, 2020);
	CHECK(TT.btn == 1 && R[nr - 1].k == 'B' && R[nr - 1].btn == 1 && count_k('M') >= 1, "tap candidate + DRAW: held motion goes out, then the button");
	tfi(0, 106, 100, 1, 2040);
	CHECK(TT.btn == 0 && TT.clicks == 0, "and no click on lift");
	/* DRAW during a pending tap click: the click is released first */
	nr = 0;
	tfi(1, 100, 100, 0, 3000); tfi(0, 100, 100, 0, 3040);
	CHECK(TT.up_pending == 1, "tap: click hold pending");
	tfi(1, 100, 100, 1, 3060);
	CHECK(TT.up_pending == 0 && TT.btn == 1, "DRAW contact during the click hold: click released, new press");
	{
		int i, edges = 0, cur = 0;
		for (i = 0; i < nr; i++) if (R[i].k == 'B' && R[i].btn != cur) { cur = R[i].btn; edges++; }
		CHECK(edges == 3 && cur == 1, "edges: down, up, down (no merged press)");
	}
	tfi(0, 100, 100, 1, 3080);
	/* abort while inking */
	tfi(1, 100, 100, 1, 4000);
	tabort(100, 100, 4010, "FIFO writer gone");
	CHECK(TT.btn == 0 && TT.ink == 0 && TT.state == TAP_IDLE && R[nr - 1].btn == 0, "abort while inking: button released, ink cleared");

	/* Left (CTL_CLICK): a click at the pointer, released after 50 ms */
	reset_tap(1, 100);
	CHECK(tap_cmd(&TT, &REC, CTL_CLICK, 5000) == 1 && TT.btn == 1 && tap_due(&TT) == 5050, "Left: button down, release due +50 ms");
	CHECK(tap_cmd(&TT, &REC, CTL_CLICK, 5010) == 0, "Left again during the hold: ignored");
	tap_tick(&TT, &REC, 5050);
	CHECK(TT.btn == 0 && R[nr - 1].btn == 0, "Left: released");
	CHECK(tap_cmd(&TT, &REC, CTL_BARREL, 5100) == 0, "Right (barrel) in mouse modes: ignored");
	tfi(1, 100, 100, 1, 5200);
	CHECK(tap_cmd(&TT, &REC, CTL_CLICK, 5210) == 0, "Left while inking: ignored");
	tfi(0, 100, 100, 1, 5220);
	/* Left while a finger slides on the pad */
	nr = 0;
	tfi(1, 100, 100, 0, 6000); tfi(1, 103, 100, 0, 6010);
	CHECK(tap_cmd(&TT, &REC, CTL_CLICK, 6020) == 1 && TT.state == TAP_MOVE, "Left during a pad contact: click; that contact is no tap any more");
	tap_tick(&TT, &REC, 6070);
	tfi(0, 103, 100, 0, 6080);
	CHECK(TT.btn == 0 && TT.clicks == 0, "lift: no extra tap click");
	/* Tablet (absolute): Left clicks at the last position */
	reset_tap(0, 200);
	tfi(1, 400, 500, 0, 0); tfi(1, 430, 500, 0, 300); tfi(0, 430, 500, 0, 320);
	nr = 0;
	CHECK(tap_cmd(&TT, &REC, CTL_CLICK, 400) == 1 && R[0].k == 'A' && R[0].btn == 1 && R[0].x == SX(430), "Tablet: Left clicks at the last position");
	tap_tick(&TT, &REC, 450);
	CHECK(TT.btn == 0, "and releases");

	/* fuzz: mouse modes never keep the button down without a finger/hold */
	bad = 0; x = 600; y = 800; t = 0;
	for (int rel = 0; rel <= 1; rel++) {
		int down = 0, ink = 0;
		reset_tap(rel, 150);
		for (k = 0; k < 30000; k++) {
			unsigned r;
			seed = seed * 1103515245u + 12345u;
			r = (seed >> 16) % 100;
			t += 7;
			if (nr > 400) nr = 0;
			if (r < 45) { x = (x + (int)(seed % 21) - 10 + 1236) % 1236; y = (y + (int)(seed % 17) - 8 + 1648) % 1648; tfi(down = 1, x, y, ink, t); }
			else if (r < 60) tfi(down = 0, x, y, ink, t);
			else if (r < 70) { ink = !ink; tfi(down, x, y, ink, t); }
			else if (r < 75) tap_cmd(&TT, &REC, CTL_CLICK, t);
			else if (r < 80) { tabort(x, y, t, "fuzz abort"); down = 0; }
			else tap_tick(&TT, &REC, t);
			if (TT.btn && !TT.fdown && !TT.up_pending) bad++;
			if (TT.state == TAP_INK && !(TT.fdown && TT.ink)) bad++;
		}
		tabort(x, y, t, "fuzz end");
		tap_tick(&TT, &REC, t + 100);
		if (TT.btn) bad++;
	}
	CHECK(bad == 0, "fuzz (2 x 30000 steps, Tablet and Mousepad, ink, Left): button only held with a finger or a click hold (%d bad)", bad);
}

/* Pen on the ep1 side: real AIO, slow host */
static void pen_queue_tests(void)
{
	char path[] = "/tmp/kusbtab-logic-p.XXXXXX";
	int fd, i, ok, cur, edges;
	int lastx = -1, lasty = -1;

	fd = mkstemp(path);
	memset(&A, 0, sizeof A);
	A.ep1 = fd;
	A.efd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
	if (fd < 0 || A.efd < 0 || sys_io_setup(4, &A.ctx) < 0) {
		printf("SKIP AIO pen queue run (io_setup: %s)\n", strerror(errno));
		if (fd >= 0) { close(fd); unlink(path); }
		return;
	}
	A.enabled = 1; A.tap_click = 1; A.mode = MODE_PEN;
	tap_init(&A.tap, 0, 200);
	A.tap.pen = 1;
	make_report(A.report, 0, 0, 0);
	make_pen_report(A.pen_report, 0, 0, 0);

	/* resend in Pen: the pen state, never the absolute pointer or a relative report */
	ep1_resend_current();
	CHECK(A.pen_pending == 1 && A.pending == 0 && A.rel_force == 0, "resend (ENABLE/RESUME) in Pen: pen report only");
	ep1_try_send();
	CHECK(A.inflight && A.inflight_buf[0] == REPORT_ID_PEN && A.cb.aio_nbytes == PEN_REPORT_LEN,
	      "pen report submitted with 8 bytes (report ID 3)");

	/* slow host: the report stays in flight while a tap and a stroke happen */
	/* round 11: a pen tap (hover, tip on lift, release by the timer) and an ink stroke */
	tap_frame_ink(&A.tap, &run_out, 1, 100, 100, SX(100), SY(100), 0, 0, NULL);
	tap_frame_ink(&A.tap, &run_out, 0, 100, 100, SX(100), SY(100), 0, 40, NULL);
	tap_tick(&A.tap, &run_out, 90);
	tap_frame_ink(&A.tap, &run_out, 1, 300, 300, SX(300), SY(300), 1, 100, NULL);
	for (i = 1; i <= 10; i++)
		tap_frame_ink(&A.tap, &run_out, 1, 300 + 5 * i, 300, SX(300 + 5 * i), SY(300), 1, 100 + 12 * i, NULL);
	tap_frame_ink(&A.tap, &run_out, 0, 360, 300, SX(360), SY(300), 1, 300, NULL);
	CHECK(A.eq.n == 9, "tap (4 edges) + ink stroke (2 edges, last move, 2 edges) queued in order (%d)", A.eq.n);
	sent_n = 0;
	drain_host(fd);
	ok = 1; cur = 0; edges = 0;
	for (i = 0; i < sent_n; i++) {
		int f = sent[i][1];
		if (sent[i][0] != REPORT_ID_PEN) ok = 0;
		if (f != cur) {
			edges++;
			if ((cur == 0 && f != PEN_INRANGE) || (cur == (PEN_TIP | PEN_INRANGE) && f != PEN_INRANGE)) ok = 0;
			if (cur == (PEN_TIP | PEN_INRANGE) && ((sent[i][2] | sent[i][3] << 8) != lastx || (sent[i][4] | sent[i][5] << 8) != lasty)) ok = 0;
		}
		if ((f & PEN_TIP) != 0 && (sent[i][6] | sent[i][7] << 8) != PEN_PRESSURE) ok = 0;
		if ((f & PEN_TIP) == 0 && (sent[i][6] | sent[i][7]) != 0) ok = 0;
		cur = f; lastx = sent[i][2] | sent[i][3] << 8; lasty = sent[i][4] | sent[i][5] << 8;
	}
	CHECK(ok && edges == 8 && cur == 0 && A.host_btn[REPORT_ID_PEN] == 0,
	      "slow host: tap and stroke reach the host in order (%d edges, %d reports); tip up at the last tip-down position; pressure %d only with the tip",
	      edges, sent_n, PEN_PRESSURE);
	CHECK(sent_n >= 2 && (sent[sent_n - 3][2] | sent[sent_n - 3][3] << 8) == SX(360),
	      "the last move (x %d) was sent with the tip down before the tip came up", SX(360));

	/* a cancelled tip-down edge goes out again before its tip-up */
	{
		uint8_t down[REPORT_MAX], up[REPORT_MAX], out[REPORT_MAX];
		make_pen_report(down, PEN_TIP | PEN_INRANGE, 5, 5);
		make_pen_report(up, PEN_INRANGE, 5, 5);
		make_pen_report(out, 0, 5, 5);
		A.eq.n = 0; A.pen_pending = 0;
		A.host_btn[REPORT_ID_PEN] = PEN_INRANGE;
		memcpy(A.inflight_buf, down, REPORT_MAX); A.inflight = 1;
		eq_push(&A.eq, up); eq_push(&A.eq, out);
		memcpy(A.pen_report, out, REPORT_MAX);
		ep1_finished(-ECONNRESET);
		CHECK(A.eq.n == 3 && memcmp(A.eq.r[A.eq.head], down, PEN_REPORT_LEN) == 0, "cancelled tip-down: back at the queue front");
		sent_n = 0; drain_host(fd);
		CHECK(sent_n == 3 && sent[0][1] == (PEN_TIP | PEN_INRANGE) && sent[1][1] == PEN_INRANGE && sent[2][1] == 0 &&
		      A.host_btn[REPORT_ID_PEN] == 0, "then tip down, tip up, out of range");
		/* a cancelled OUT OF RANGE (tip already up): resent too, so the pen never stays hovering */
		A.host_btn[REPORT_ID_PEN] = PEN_INRANGE;
		memcpy(A.inflight_buf, out, REPORT_MAX); A.inflight = 1;
		ep1_finished(-ECONNRESET);
		CHECK(A.eq.n == 1 && A.eq.r[A.eq.head][1] == 0, "cancelled out-of-range edge: requeued");
		sent_n = 0; drain_host(fd);
		CHECK(A.host_btn[REPORT_ID_PEN] == 0, "host ends out of range");
		/* a cancelled tip-down MOVE (state unchanged): only the latest pen state again */
		make_pen_report(A.pen_report, PEN_TIP | PEN_INRANGE, 9, 9);
		A.host_btn[REPORT_ID_PEN] = PEN_TIP | PEN_INRANGE;
		memcpy(A.inflight_buf, A.pen_report, REPORT_MAX); A.inflight = 1;
		ep1_finished(-ECONNRESET);
		CHECK(A.eq.n == 0 && A.pen_pending == 1 && A.pending == 0, "cancelled pen move: latest pen state resent, no absolute report");
		sent_n = 0; drain_host(fd);
		run_pen(PEN_INRANGE, 9, 9, NULL); run_pen(0, 9, 9, NULL);
		sent_n = 0; drain_host(fd);
		CHECK(A.host_btn[REPORT_ID_PEN] == 0, "and lifted");
	}

	/* overflow with the host's tip down: tip up is still sent before out of range */
	A.inflight = 1; memcpy(A.inflight_buf, A.pen_report, REPORT_MAX);   /* stuck */
	A.host_btn[REPORT_ID_PEN] = PEN_TIP | PEN_INRANGE;
	for (i = 0; i < 12; i++) {
		tap_frame_ink(&A.tap, &run_out, 1, 600 + i, 600, SX(600 + i), SY(600), 1, 1000 + 30 * i, NULL);
		tap_frame_ink(&A.tap, &run_out, 0, 600 + i, 600, SX(600 + i), SY(600), 1, 1010 + 30 * i, NULL);
	}
	CHECK(A.eq.overflows >= 1 && A.eq.n <= EQ_MAX, "pen overflow: queue bounded (%d queued, %u overflows)", A.eq.n, A.eq.overflows);
	A.inflight = 0;
	sent_n = 0; drain_host(fd);
	ok = sent_n > 0 && sent[sent_n - 1][1] == 0 && A.host_btn[REPORT_ID_PEN] == 0;
	for (i = 1; i < sent_n; i++)
		if (sent[i - 1][1] == (PEN_TIP | PEN_INRANGE) && sent[i][1] == 0) ok = 0;
	CHECK(ok, "pen overflow: host ends out of range, never tip down -> out without tip up (%d reports)", sent_n);
	/* overflow right when the host has the tip down and the newest state is out */
	A.eq.n = 0; A.pen_pending = 0;
	make_pen_report(A.pen_report, 0, 77, 88);
	A.host_btn[REPORT_ID_PEN] = PEN_TIP | PEN_INRANGE;
	ep1_overflow();
	CHECK(A.eq.n == 1 && A.eq.r[A.eq.head][1] == PEN_INRANGE && (A.eq.r[A.eq.head][2] | A.eq.r[A.eq.head][3] << 8) == 77 &&
	      A.pen_pending == 1, "ep1_overflow: tip up (in range) queued at the last position, then the latest state");
	sent_n = 0; drain_host(fd);
	CHECK(sent_n == 2 && sent[0][1] == PEN_INRANGE && sent[1][1] == 0, "sent: tip up, out of range");

	/* mode change Pen -> Mousepad with the tip down, through run_set_mode */
	fifo_gain = 0; A.mouse_gain = 100;
	tap_frame_ink(&A.tap, &run_out, 1, 800, 800, SX(800), SY(800), 1, 5000, NULL);
	run_set_mode(MODE_MOUSE);
	sent_n = 0; drain_host(fd);
	CHECK(A.mode == MODE_MOUSE && A.host_btn[REPORT_ID_PEN] == 0 && A.tap.pflags == 0 && !A.tap.pen,
	      "Pen -> Mousepad mid-stroke: the host's pen ends out of range");
	run_set_mode(MODE_PEN);
	CHECK(A.mode == MODE_PEN && A.tap.pen, "Mousepad -> Pen");
	/* RESUME in Pen with exactly the newest pen state still queued: no resend flag */
	A.pen_pending = 0;
	A.inflight = 1; memcpy(A.inflight_buf, A.pen_report, REPORT_MAX);
	A.pen_pending = ep1_resume_pending(A.pen_pending, A.inflight,
		memcmp(A.inflight_buf, A.pen_report, PEN_REPORT_LEN) == 0);
	CHECK(A.pen_pending == 0, "RESUME rule: newest pen state still queued -> not marked again");
	A.inflight = 0;

	close(A.efd); close(fd); unlink(path);
	memset(&A, 0, sizeof A);
}

/* D6: ep1 resubmission holdoff schedule */
static void holdoff_tests(void)
{
	static const int want[] = { 50, 100, 200, 400, 800, 1000, 1000, 1000 };
	int cur = 0, i, ok = 1;
	for (i = 0; i < (int)(sizeof want / sizeof want[0]); i++) {
		int w = ep1_holdoff_next(&cur);
		if (w != want[i]) {
			CHECK(0, "holdoff step %d: %d, want %d", i, w, want[i]);
			ok = 0;
		}
	}
	CHECK(ok, "holdoff 50, 100, 200, 400, 800, 1000, 1000, 1000 ms (round 7: cap 1 s)");
	cur = 0;                                     /* a completed report resets */
	CHECK(ep1_holdoff_next(&cur) == 50 && ep1_holdoff_next(&cur) == 100, "after a success: 50 ms again");

	/* round 7: cancel only when a NEWER state waits behind the stuck one */
	CHECK(ep1_should_cancel(1, 0, 1, 1000, 0) == 1, "1 s old + newer state pending -> cancel");
	CHECK(ep1_should_cancel(1, 0, 0, 99999, 0) == 0, "newest state in flight -> never cancelled (stays queued)");
	CHECK(ep1_should_cancel(1, 0, 1, 999, 0) == 0, "younger than 1 s -> wait");
	CHECK(ep1_should_cancel(1, 1, 1, 99999, 0) == 0, "cancel already sent -> no second cancel");
	CHECK(ep1_should_cancel(0, 0, 1, 99999, 0) == 0, "nothing in flight -> nothing");
	CHECK(ep1_resume_pending(0, 1, 1) == 0 && ep1_should_cancel(1, 0, ep1_resume_pending(0, 1, 1), 99999, 0) == 0,
	      "RESUME with the current state still queued: pending stays 0, queued report not cancelled");
	CHECK(ep1_resume_pending(0, 1, 0) == 1, "RESUME, queued report is older than the current state -> pending");
	CHECK(ep1_resume_pending(0, 0, 0) == 1, "RESUME, nothing in flight -> send current state once");
	CHECK(ep1_resume_pending(1, 1, 1) == 1, "RESUME keeps an already set pending flag");
	{
		/* model of a host that never polls, 60 s, through the same
		 * decision functions as the loop (10 ms ticks) */
		int pass;
		for (pass = 0; pass < 2; pass++) {
			int64_t tm, since = 0, resend = 0;
			int inflight = 0, pend = 1, cs = 0, subs = 0, cancels = 0;
			cur = 0;
			for (tm = 0; tm < 60000; tm += 10) {
				if (pass == 1)
					pend = 1;                 /* new input every tick */
				if (ep1_should_cancel(inflight, cs, pend, tm, since)) {
					cancels++;               /* completes at once */
					inflight = 0; cs = 0; pend = 1;
					resend = tm + ep1_holdoff_next(&cur);
				}
				if (ep1_can_submit(1, 0, inflight, pend, tm, resend)) {
					subs++; inflight = 1; since = tm; pend = 0;
				}
			}
			if (pass == 0)
				CHECK(subs == 1 && cancels == 0,
				      "non-polling host, no new input: %d submit, %d cancels (newest stays queued)", subs, cancels);
			else
				CHECK(cancels <= 33 && cancels >= 25,
				      "non-polling host, new input all the time: %d cancel cycles per minute (~2 s each)", cancels);
		}
	}
}

/* ---------------- --exit-if-gone with fake /proc trees ---------------- */
static char fake[256];

/* fake /proc/<pid>: comm, cmdline (args separated by '|'), stat */
static void mkproc(int pid, const char *comm, const char *args, char state, int ppid)
{
	char p[400], c[256];
	FILE *f;
	size_t i;
	snprintf(p, sizeof p, "%s/%d", fake, pid);
	mkdir(p, 0755);
	snprintf(p, sizeof p, "%s/%d/comm", fake, pid);
	if ((f = fopen(p, "w"))) { fprintf(f, "%s\n", comm); fclose(f); }
	snprintf(c, sizeof c, "%s", args);
	for (i = 0; c[i]; i++)
		if (c[i] == '|') c[i] = 0;
	snprintf(p, sizeof p, "%s/%d/cmdline", fake, pid);
	if ((f = fopen(p, "w"))) { fwrite(c, 1, strlen(args) + 1, f); fclose(f); }
	snprintf(p, sizeof p, "%s/%d/stat", fake, pid);
	if ((f = fopen(p, "w"))) {
		fprintf(f, "%d (%s) %c %d %d %d 0 -1 4194304 100 0 0 0 1 2 0 0 20 0 1 0 100\n",
			pid, comm, state, ppid, pid, pid);
		fclose(f);
	}
}

static void rmproc(int pid)
{
	char p[400];
	static const char *const files[] = { "comm", "cmdline", "stat" };
	int i;
	for (i = 0; i < 3; i++) {
		snprintf(p, sizeof p, "%s/%d/%s", fake, pid, files[i]);
		unlink(p);
	}
	snprintf(p, sizeof p, "%s/%d", fake, pid);
	rmdir(p);
}

static void kindle_tree(void)
{
	/* as seen on the Kindle (pids from the round-5 review) */
	mkproc(1, "init", "/sbin/init", 'S', 0);
	mkproc(500, "dropbear", "dropbear|-p|2222", 'S', 1);
	mkproc(23365, "koreader.sh", "/bin/sh|/var/tmp/koreader.sh|--asap", 'S', 1);
	mkproc(28280, "reader.lua", "./luajit|./reader.lua|--asap", 'S', 23365);
	mkproc(28285, "reader.lua", "./luajit|./reader.lua|--asap", 'S', 28280);
	mkproc(28286, "reader.lua", "./luajit|./reader.lua|--asap", 'S', 28285);
}

static void clear_tree(void)
{
	DIR *d = opendir(fake);
	struct dirent *de;
	int pids[256], n = 0, i;
	if (!d) return;
	while ((de = readdir(d)) != NULL && n < 256)
		if (proc_is_pid(de->d_name))
			pids[n++] = atoi(de->d_name);
	closedir(d);
	for (i = 0; i < n; i++)
		rmproc(pids[i]);
}

static void gone_fake_tests(void)
{
	int P = -7, misses = 0;
	char st;
	int pp;

	snprintf(fake, sizeof fake, "/tmp/kusbtab-logic-proc.%d", (int)getpid());
	mkdir(fake, 0755);
	proc_root = fake;

	/* 1. main + children alive */
	kindle_tree();
	CHECK(gone_find_parent("reader.lua", &P) == 1 && P == 23365,
	      "Kindle tree: root's parent is koreader.sh 23365 (got %d)", P);
	CHECK(gone_count("reader.lua", P) == 1, "only the main process counts (children have PPid 28280/28285)");

	/* 2. main dead, orphaned child reparented to pid 1 */
	rmproc(28280);
	mkproc(28285, "reader.lua", "./luajit|./reader.lua|--asap", 'S', 1);
	CHECK(gone_count("reader.lua", P) == 0, "main dead + orphan (PPid 1) -> gone");
	misses = 0; gone_update(&misses, gone_count("reader.lua", P));
	CHECK(gone_update(&misses, gone_count("reader.lua", P)) == 1, "two polls -> restore");
	CHECK(gone_find_parent("reader.lua", &P) == 0 && P == 23365,
	      "at start this state is refused (orphan is no root; its child's parent is NAME)");
	/* 2b. orphan reparented to a subreaper instead */
	mkproc(700, "subreaper", "/sbin/subreaper", 'S', 1);
	mkproc(28285, "reader.lua", "./luajit|./reader.lua|--asap", 'S', 700);
	CHECK(gone_count("reader.lua", P) == 0, "main dead + orphan (PPid 700, another process) -> gone");
	clear_tree();

	/* 3. a NAME process with a different PPid */
	kindle_tree();
	mkproc(800, "sh", "/bin/sh|-c|x", 'S', 1);
	mkproc(900, "reader.lua", "./luajit|./reader.lua", 'S', 800);
	CHECK(gone_find_parent("reader.lua", &P) == -2, "two roots under different parents at start -> ambiguous, refused");
	P = 23365;
	rmproc(28280);
	CHECK(gone_count("reader.lua", P) == 0, "main dead: a reader.lua under another parent does not count");
	rmproc(900); rmproc(800);
	clear_tree();

	/* 3b. round 7: "pidof reader.lua" / "grep reader.lua" from an ssh
	 * shell are not a second root */
	kindle_tree();
	mkproc(801, "sh", "-sh", 'S', 500);
	mkproc(901, "pidof", "pidof|reader.lua", 'S', 801);
	mkproc(902, "grep", "/bin/grep|-n|x", 'S', 801);          /* argv[1] not NAME anyway */
	mkproc(903, "grep", "grep|reader.lua|/tmp/kusbtab.log", 'S', 801);
	mkproc(904, "pgrep", "/usr/bin/pgrep|reader.lua", 'S', 801);
	CHECK(gone_find_parent("reader.lua", &P) == 1 && P == 23365,
	      "pidof/grep/pgrep reader.lua under an ssh shell: not roots, start check ok (got P %d)", P);
	CHECK(gone_count("reader.lua", 23365) == 1, "and they do not count as KOReader either");
	CHECK(proc_is_name_tool("/bin/grep") && proc_is_name_tool("pidof") && !proc_is_name_tool("sh") &&
	      !proc_is_name_tool("/bin/sh") && !proc_is_name_tool("luajit") && !proc_is_name_tool("busybox"),
	      "name-tool list: grep/pidof yes; sh/luajit/busybox no");
	mkproc(905, "watcher", "/bin/sh|/tmp/reader.lua", 'S', 801);  /* #! script named NAME */
	CHECK(gone_find_parent("reader.lua", &P) == -2,
	      "a real second NAME root (/bin/sh /tmp/reader.lua) under another parent is still ambiguous");
	rmproc(905);
	/* the start retry: a transient second root that is gone within the
	 * 1 s retry is not refused; one that stays is */
	mkproc(906, "reader.lua", "./luajit|./reader.lua", 'S', 801);
	{
		pid_t c = fork();
		int r, st2;
		int64_t t0 = now_ms();
		if (c == 0) {
			struct timespec ts = { 0, 200 * 1000 * 1000 };
			nanosleep(&ts, NULL);
			rmproc(906);
			_exit(0);
		}
		r = gone_start_scan("reader.lua", &P);
		waitpid(c, &st2, 0);
		CHECK(r == 1 && P == 23365 && now_ms() - t0 >= 900,
		      "start scan: transient ambiguity gone after 200 ms -> retried after 1 s -> ok (r %d)", r);
	}
	mkproc(906, "reader.lua", "./luajit|./reader.lua", 'S', 801);
	CHECK(gone_start_scan("reader.lua", &P) == -2, "start scan: ambiguity that stays -> still refused");
	rmproc(906);
	CHECK(gone_start_scan("reader.lua", &P) == 1 && P == 23365, "start scan: clear tree -> ok at once");
	clear_tree();

	/* 4. zombie */
	kindle_tree();
	CHECK(gone_find_parent("reader.lua", &P) == 1 && P == 23365, "tree ok");
	mkproc(28280, "reader.lua", "./luajit|./reader.lua|--asap", 'Z', 23365);
	CHECK(gone_count("reader.lua", P) == 0, "zombie main (not yet reaped by koreader.sh) does not count");
	CHECK(gone_find_parent("reader.lua", &P) == 0, "zombie main at start -> refused");
	mkproc(28280, "reader.lua", "./luajit|./reader.lua|--asap", 'X', 23365);
	CHECK(gone_count("reader.lua", 23365) == 0, "dead (X) does not count");
	clear_tree();

	/* 5. comm with spaces and parentheses */
	mkproc(1, "init", "/sbin/init", 'S', 0);
	mkproc(40, "my (sh) x", "/bin/sh|/tmp/w", 'S', 1);
	mkproc(41, "a) b (c", "/tmp/a) b (c", 'S', 40);
	CHECK(proc_stat("41", &st, &pp) == 0 && st == 'S' && pp == 40, "stat parsed after the LAST ')' (state %c ppid %d)", st, pp);
	CHECK(gone_find_parent("a) b (c", &P) == 1 && P == 40 && gone_count("a) b (c", 40) == 1,
	      "name with spaces/parentheses found, parent 40");
	/* a comm crafted to look like a zombie with another parent */
	mkproc(42, "x) Z 1 (", "/bin/x", 'S', 40);
	CHECK(proc_stat("42", &st, &pp) == 0 && st == 'S' && pp == 40, "crafted comm 'x) Z 1 (' does not fool the parser");
	mkproc(43, "reader.lua", "reader.lua", 'S', 40);   /* comm exactly the name */
	CHECK(gone_count("reader.lua", 40) == 1, "match by comm alone");
	mkproc(44, "luajit", "/usr/bin/luajit|/mnt/us/koreader/reader.lua", 'S', 40);
	CHECK(gone_count("reader.lua", 40) == 2, "match by basename of argv[1]");
	clear_tree();

	/* 6. restart (exit 85): koreader.sh starts a new reader.lua under the
	 *    same parent; one poll in the gap = one miss, never a restore */
	kindle_tree();
	CHECK(gone_find_parent("reader.lua", &P) == 1 && P == 23365, "tree ok");
	misses = 0;
	CHECK(gone_update(&misses, gone_count("reader.lua", P)) == 0 && misses == 0, "poll 1: running");
	rmproc(28286); rmproc(28285); rmproc(28280);                      /* old KOReader exits */
	CHECK(gone_update(&misses, gone_count("reader.lua", P)) == 0 && misses == 1, "poll 2 (in the gap): one miss, no restore");
	mkproc(29001, "reader.lua", "./luajit|./reader.lua", 'S', 23365);   /* relaunched */
	mkproc(29005, "reader.lua", "./luajit|./reader.lua", 'S', 29001);
	CHECK(gone_update(&misses, gone_count("reader.lua", P)) == 0 && misses == 0, "poll 3: new reader.lua under the same parent counts, misses reset");
	rmproc(29005); rmproc(29001);
	gone_update(&misses, gone_count("reader.lua", P));
	CHECK(gone_update(&misses, gone_count("reader.lua", P)) == 1, "a gap spanning two polls (>= 2 s) -> restore");
	clear_tree();

	/* 7. /proc unreadable: no change */
	proc_root = "/nonexistent-kusbtab-proc";
	misses = 1;
	CHECK(gone_count("reader.lua", 23365) == -1 && gone_find_parent("reader.lua", &P) == -1, "/proc unreadable -> -1");
	CHECK(gone_update(&misses, gone_count("reader.lua", 23365)) == 0 && misses == 1, "-1 changes nothing");

	proc_root = "/proc";
	rmdir(fake);
}

/* --exit-if-gone against the real /proc */
static void gone_tests(const char *argv0)
{
	int misses = 0, P = 0, fds[2];
	const char *base = strrchr(argv0, '/');
	pid_t z, live, mainp, orphan = 0;
	char want[16];

	CHECK(gone_update(&misses, 1) == 0 && misses == 0, "found");
	CHECK(gone_update(&misses, 0) == 0 && misses == 1, "one miss: not yet");
	CHECK(gone_update(&misses, -1) == 0 && misses == 1, "/proc error: no change");
	CHECK(gone_update(&misses, 1) == 0 && misses == 0, "found again: reset");
	gone_update(&misses, 0);
	CHECK(gone_update(&misses, 0) == 1, "two misses in a row: gone");

	base = base ? base + 1 : argv0;
	snprintf(want, sizeof want, "%s", base);
	CHECK(gone_find_parent(want, &P) == 1 && P == (int)getppid(), "own process '%s': parent %d (getppid %d)",
	      want, P, (int)getppid());
	CHECK(gone_count(want, P) == 1, "own process counted");
	CHECK(gone_find_parent("kusbtab-nonexist", &P) == 0, "unknown name not found");

	/* a live process whose comm is kz_live_test, and a zombie */
	live = fork();
	if (live == 0) { prctl(PR_SET_NAME, "kz_live_test"); pause(); _exit(0); }
	z = fork();
	if (z == 0) { prctl(PR_SET_NAME, "kz_zomb_test"); _exit(0); }
	usleep(300000);
	CHECK(gone_find_parent("kz_live_test", &P) == 1 && P == (int)getpid() && gone_count("kz_live_test", P) == 1,
	      "live child found, parent = us");
	CHECK(gone_find_parent("kz_zomb_test", &P) == 0, "zombie does not count");
	kill(live, SIGKILL);
	waitpid(live, NULL, 0);
	waitpid(z, NULL, 0);
	CHECK(gone_count("kz_live_test", (int)getpid()) == 0, "gone after exit");

	/* the round-5 review case with real processes: the main process forks
	 * a child with the same name, then the main process dies */
	if (pipe(fds) == 0) {
		mainp = fork();
		if (mainp == 0) {
			pid_t c;
			prctl(PR_SET_NAME, "kz_orph_test");
			c = fork();
			if (c == 0) { close(fds[0]); close(fds[1]); pause(); _exit(0); }   /* same comm */
			if (write(fds[1], &c, sizeof c) < 0) { /* ignore */ }
			pause();
			_exit(0);
		}
		close(fds[1]);
		if (read(fds[0], &orphan, sizeof orphan) != sizeof orphan)
			orphan = 0;
		close(fds[0]);
		usleep(200000);
		CHECK(gone_find_parent("kz_orph_test", &P) == 1 && P == (int)getpid(), "real: root = main, parent = us");
		CHECK(gone_count("kz_orph_test", P) == 1, "real: main + child alive -> 1 (child not counted)");
		kill(mainp, SIGKILL);
		waitpid(mainp, NULL, 0);
		usleep(200000);
		CHECK(orphan > 0 && kill(orphan, 0) == 0, "real: orphaned child %d still alive with the same name", (int)orphan);
		CHECK(gone_count("kz_orph_test", P) == 0, "real: main dead + orphan -> gone");
		if (orphan > 0)
			kill(orphan, SIGKILL);
	}
}

static void write_pid(const char *txt)
{
	char p[300];
	FILE *f;
	snprintf(p, sizeof p, "%s/pid", lockdir);
	f = fopen(p, "w");
	if (f) { fputs(txt, f); fclose(f); }
}

int main(int argc, char **argv)
{
	char buf[32];
	pid_t child;
	int64_t t0;
	(void)argc;

	/* ---- fix 1: ep0 error decisions ---- */
	CHECK(ep0_error_action(EAGAIN) == EP0_CONTINUE, "EAGAIN");
	CHECK(ep0_error_action(EIDRM) == EP0_CONTINUE, "EIDRM");
	CHECK(ep0_error_action(EINTR) == EP0_BACKOFF, "EINTR");
	CHECK(ep0_error_action(EBUSY) == EP0_BACKOFF, "EBUSY (setup pending, mtu3 req still queued)");
	CHECK(ep0_error_action(EL2HLT) == EP0_BACKOFF, "EL2HLT");
	CHECK(ep0_error_action(ESRCH) == EP0_BACKOFF, "ESRCH");
	CHECK(ep0_error_action(EBADFD) == EP0_FATAL, "EBADFD (unbound) must be fatal");
	CHECK(ep0_error_action(ENODEV) == EP0_FATAL, "ENODEV");
	CHECK(ep0_error_action(EFAULT) == EP0_FATAL, "EFAULT");
	CHECK(ep0_error_action(EINVAL) == EP0_FATAL, "EINVAL");
	CHECK(ep0_error_action(0) == EP0_FATAL, "0 is not a known soft error");

	/* ---- fix 8: resend after a failed/cancelled report ---- */
	CHECK(ep1_needs_resend(-ECONNRESET, 1) == 1, "cancelled while enabled -> resend");
	CHECK(ep1_needs_resend(-ESHUTDOWN, 1) == 1, "error while enabled -> resend");
	CHECK(ep1_needs_resend(-ECONNRESET, 0) == 0, "not enabled -> no resend");
	CHECK(ep1_needs_resend(REPORT_LEN, 1) == 0, "success -> no resend");

	/* ---- fix 9 / 11: sizes ---- */
	CHECK(sizeof(struct kernel_old_ts) == 2 * sizeof(long), "kernel_old_ts layout");
	CHECK(sizeof(now_ms()) == 8, "now_ms is 64-bit");
	t0 = now_ms();
	CHECK(t0 > 0, "now_ms > 0");

	/* ---- fix 7: restore lock ownership ---- */
	snprintf(lockdir, sizeof lockdir, "/tmp/kusbtab-logic-test.%d", (int)getpid());
	mkdir(lockdir, 0700);
	/* "restore script" basename = this test's own name, so OUR pid counts
	 * as a live restore (its cmdline contains that name). */
	A.restore = argv[0];

	snprintf(buf, sizeof buf, "%d\n", (int)getpid());
	write_pid(buf);
	CHECK(restore_lock_owner() == (int)getpid(), "live owner with matching cmdline");

	child = fork();                    /* alive, but cmdline does not match */
	if (child == 0) { execlp("sleep", "sleep", "5", (char *)NULL); _exit(127); }
	usleep(200000);
	snprintf(buf, sizeof buf, "%d\n", (int)child);
	write_pid(buf);
	CHECK(restore_lock_owner() == 0, "recycled pid (other program) -> stale");
	kill(child, SIGKILL);
	waitpid(child, NULL, 0);
	CHECK(restore_lock_owner() == 0, "dead pid -> stale");

	write_pid("");
	t0 = now_ms();
	CHECK(restore_lock_owner() == 0, "empty pid file -> stale after re-read");
	CHECK(now_ms() - t0 >= 900, "empty pid file waits ~1 s before deciding (%lld ms)",
	      (long long)(now_ms() - t0));

	{
		char p[300];
		snprintf(p, sizeof p, "%s/pid", lockdir);
		unlink(p);
		rmdir(lockdir);
	}

	fifo_tests();
	fifo_path_tests();
	synth_tests();
	ep1_tests();
	holdoff_tests();
	tap_tests();
	rel_tests();
	tap_fifo_tests();
	pen_tests();
	r11_fifo_tests();
	r11_stop_e2e_tests();
	r11_mouse_tests();
	queue_tests();
	pen_queue_tests();
	gone_fake_tests();
	gone_tests(argv[0]);

	printf("logic_check: %d checks, %d failures\n", checks, fails);
	return fails ? 1 : 0;
}
