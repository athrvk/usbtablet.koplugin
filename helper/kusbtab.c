/*
 * kusbtab.c - Kindle USB tablet helper (FunctionFS HID function in userspace)
 * ===========================================================================
 *
 * What this program does, in one paragraph:
 *   The Kindle kernel (4.9.77-lab126) ships usb_f_fs.ko ("FunctionFS"). With it,
 *   a normal program can *be* a USB function: it writes USB descriptors into
 *   /dev/ffs/ep0, the kernel exposes an endpoint file /dev/ffs/ep1, and every
 *   time the program writes a few bytes to ep1 the PC receives them as an
 *   interrupt-IN packet. We describe ourselves as a HID "absolute pointer"
 *   (like a touch screen / the QEMU usb-tablet), read the Kindle's touch panel
 *   (/dev/input/event1) and send the finger position to the PC.
 *
 * Modes:
 *   kusbtab --dump-descriptors      print the blobs as hex (any machine, no I/O)
 *   kusbtab --selftest [--seconds N] read event1 only, print coordinates (no USB)
 *   kusbtab --synthetic --selftest [--seconds N]  print generated reports (no USB)
 *   kusbtab --selftest --touch-src FIFO [--seconds N]  create FIFO, print the
 *           scaled coordinates of frames written to it, remove it (no USB)
 *   kusbtab --ffs /dev/ffs --input /dev/input/event1 --power /dev/input/event0
 *           --restore /tmp/restore.sh        normal run (started by setup.sh)
 *   Touch source of a normal run (exactly one):
 *     --input DEV      evdev device (default /dev/input/event1). NOT usable
 *                      while KOReader runs: KOReader holds EVIOCGRAB on it.
 *     --synthetic      no touch source: the pointer traces a slow square and
 *                      clicks every --synthetic-click-every N s (default 5,
 *                      0 = never); --synthetic-seconds S ends the run (and
 *                      restores) after S s (default 0 = never)
 *     --touch-src FIFO 16-byte armhf input_event records written by a
 *                      KOReader plugin (see "FIFO touch source" below);
 *                      --touch-range XMAX YMAX (default 1235 1647);
 *                      --tap-click: tap = click, sliding only moves,
 *                      double tap, tap-drag; Mousepad (relative, report ID
 *                      2, default), Tablet (absolute, ID 1) or Pen (pen
 *                      digitizer, ID 3, no tap logic: finger = pen tip)
 *                      picked by the plugin's mode control record;
 *                      --mouse-gain PCT
 *   Extra options: --swap-xy --invert-x --invert-y (touch-panel orientation)
 *                  --no-power (ignore --power; for tests)
 *                  --exit-if-gone NAME (restore when the process NAME that
 *                  was running at start is gone; see proc_* below)
 *
 * Exit paths (normal run), all of which close every /dev/ffs file and then
 * start the restore script (fork + exec /bin/sh <restore>):
 *   - FUNCTIONFS_DISABLE or FUNCTIONFS_UNBIND event (cable unplugged / gadget
 *     removed), or the UDC state file going back to "not attached" after we
 *     were configured (secondary unplug detection, polled once a second)
 *   - KEY_POWER (code 116) press on /dev/input/event0
 *   - --synthetic-seconds elapsed; --exit-if-gone NAME: no live process NAME
 *     under the parent recorded at start, for two checks in a row (checked
 *     once a second for the whole run)
 *   - NOT when a FIFO writer exits: that only lifts the pen (see below)
 *   - SIGTERM / SIGINT, or a fatal error (SIGHUP is ignored so that an ssh
 *     session closing does not stop the tablet)
 *   Exception: if /tmp/kusbtab.restore.lock exists, the pid stored in it is
 *   alive AND /proc/<pid>/cmdline names the restore script, restore.sh is
 *   already running (it is probably the one that sent us SIGTERM), so we do
 *   NOT start a second copy. (An empty pid file is re-read after 1 s.)
 *
 * Why closing the files matters: in f_fs.c, when the last open ep0/ep file is
 * closed, ffs_data_closed() -> ffs_data_reset() -> ffs_closed() calls
 * unregister_gadget_item(), i.e. the kernel itself unbinds the gadget from the
 * UDC. (Read in ~/kbuild/drivers/usb/gadget/function/f_fs.c; not seen running.)
 * CAVEAT: an AIO request that is still queued holds a reference to the ep1
 * file, so close(ep1) is then NOT the last close; the final release (and the
 * unbind) only happens when that request completes or when the kernel tears
 * the AIO context down at process exit (exit_aio), i.e. possibly while the
 * forked restore.sh is already running. That is why the exit path cancels and
 * reaps the in-flight request first, and why restore.sh still clears the UDC
 * itself (both paths take the configfs gadget lock, so they serialize).
 *
 * ep0 on this UDC (mtu3, drivers/usb/mtu3/mtu3_gadget_ep0.c), what matters:
 *   - For a control request WITHOUT a data stage (SET_IDLE etc.) mtu3 ACKs the
 *     status stage by itself as soon as f_fs returns from setup(). The
 *     zero-length read() f_fs expects from us then only queues a request that
 *     mtu3 completes when the NEXT SETUP packet arrives.
 *   - mtu3_ep0_dequeue() is a stub (-EINVAL). If our read() is interrupted,
 *     the request stays queued and f_fs stays in "setup pending". Further
 *     reads then fail at once with EBUSY (OUT) or EL2HLT (IN: f_fs tries a
 *     stall and clears its state); poll() reports POLLIN all the time. The
 *     next host event clears the f_fs state (read returns EIDRM once).
 *   => those errors are NOT fatal; ep0 is just left out of poll() for
 *      EP0_BACKOFF_MS (see ep0_error_action()).
 *
 * ---------------------------------------------------------------------------
 * IMPORTANT design choice: ep1 is written with Linux AIO (io_submit), never
 * with write().
 *   1. A plain write() to ep1 in this kernel waits (wait_for_completion) until
 *      the PC actually polls the endpoint. O_NONBLOCK does not change that.
 *      If the PC stops polling (sleep, driver problem) write() would hang:
 *      exactly the old f_hid hang risk. With AIO the request is queued and we
 *      get the result later through an eventfd, and we can io_cancel() it.
 *   2. The Amazon/MediaTek copy of f_fs.c starts a self-rearming delayed work
 *      ("wmonitor", every 5 s, never cancelled) the first time anybody does a
 *      *synchronous* ep write. If usb_f_fs.ko were later rmmod'ed, that timer
 *      would fire into freed module code -> oops -> reboot. The AIO path does
 *      not start that work. So: never write() to ep1. (See ffs_epfile_io(),
 *      the "if (!io_data->read) { static bool inited; ..." block.)
 * ---------------------------------------------------------------------------
 *
 * Only integer math is used (no floating point anywhere).
 * Build: see Makefile in this folder. Static, so it does not depend on the
 * Kindle's libc.
 */

#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/aio_abi.h>
#include <linux/input.h>
#include <linux/usb/ch9.h>
#include <linux/usb/functionfs.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* ======================================================================== */
/* Fixed paths and limits                                                   */
/* ======================================================================== */

#define LOG_PATH        "/tmp/kusbtab.log"
#define LOG_MAX_BYTES   (128 * 1024)     /* log is truncated when larger     */
#define PID_PATH        "/tmp/kusbtab.pid"
#ifndef RESTORE_LOCK  /* overridable only for the PC test tests/logic_check.c */
#define RESTORE_LOCK    "/tmp/kusbtab.restore.lock" /* dir made by restore.sh */
#endif
#define DEFAULT_RESTORE "/tmp/restore.sh"

#define HID_MAX         32767            /* HID logical range 0..32767       */
#define AIO_TIMEOUT_MS  1000             /* cancel an ep1 report after this  */
#define EP0_GUARD_MS    500              /* max time for an ep0 data stage   */
#define EP0_READ_GUARD_MS 200            /* max time for an ep0 event read   */
#define EP0_BACKOFF_MS  100              /* leave ep0 out of poll() this long */
#define UDC_POLL_MS     1000             /* how often we read the UDC state  */
#define GONE_POLL_MS    1000             /* --exit-if-gone check interval    */

/* Synthetic mode: a square with corners at 25% / 75% of 0..32767 */
#define SYN_LO          8191
#define SYN_HI          24575
#define SYN_SIDE_MS     2000             /* one side of the square            */
#define SYN_STEP_MS     50               /* position changes in 50 ms steps   */
#define SYN_CLICK_MS    300              /* button held this long per click   */

/* FIFO touch source */
#define DEFAULT_FIFO    "/tmp/kusbtab.fifo"
#define FIFO_REC_LEN    16               /* armhf struct input_event          */
#define FIFO_SILENCE_MS 500              /* pen down + no record -> pen up    */
#define FIFO_PARTIAL_MS 100              /* drop an incomplete record after   */
#define FIFO_HUP_BACKOFF_MS 1000         /* if POLLHUP persists after reopen;
					    also the reopen retry interval    */
#define FIFO_OPEN_LOG_MS 30000           /* log a failing reopen at most this often */
#define FIFO_OPEN_MAX_FAILS 60           /* then give up on the FIFO (USB stays up) */
#define FIFO_POS_LIMIT  (1 << 20)        /* |X|,|Y| above this = garbage      */
#define FIFO_CTL_MAGIC  0x4B540000u      /* EV_MSC MSC_RAW value 0x4B54ssmm:
					  * control record ("KT"); low byte mm: */
/* round 11: control commands in the low byte (mm) of a control record.
 * mm 1..3 (and anything not listed here) is a MODE record as before. */
#define CTL_INK_OFF     0x10             /* per frame: DRAW not active        */
#define CTL_INK_ON      0x11             /* per frame: DRAW active (ink)      */
#define CTL_CLICK       0x20             /* one left click (mouse modes)      */
#define CTL_BARREL      0x21             /* one barrel-button click (Pen)     */
#define CTL_RANGE_X     0x30             /* 0x30..0x37: X max = (mm & 7) << 8 | ss */
#define CTL_RANGE_Y     0x38             /* 0x38..0x3f: Y max likewise        */
#define RANGE_MIN       16               /* smaller ranges are ignored        */

/* --tap-click (round 8). Times in ms, distances in raw panel units
 * (1236 x 1648 at 300 ppi: 25 units = 2.1 mm, 60 units = 5.1 mm). */
#define TAP_MAX_MS      250              /* a tap is shorter than this        */
#define TAP_SLOP        25               /* ... and moves less than this      */
#define TAP_CLICK_MS    50               /* click: button held this long      */
#define DTAP_GAP_MS     400              /* lift -> next down for a 2nd tap   */
#define DTAP_SLOP       60               /* 2nd tap this close to the 1st     */
/* Mousepad gain: counts per raw unit x 100 (--mouse-gain); 100 = 1:1.
 * No acceleration here: the host's pointer settings do that. */
#define MOUSE_GAIN_DEFAULT 100
#define EQ_MAX          16               /* ep1 queue of button edges         */

/* ep1 resubmission holdoff after a failed/cancelled report (host not
 * polling): 50 ms, doubling, at most 1 s; back to 50 ms after a success.
 * (Round 7: cap 5 s -> 1 s. A cancel now only happens when a NEWER state
 * is waiting, see ep1_should_cancel(), so the cap no longer delays the
 * final state, and a short cap keeps a resumed host up to date.) */
#define EP1_HOLDOFF_MIN_MS 50
#define EP1_HOLDOFF_MAX_MS 1000
#define DEFAULT_RANGE_X 1235             /* this Kindle's event1 X max        */
#define DEFAULT_RANGE_Y 1647             /* this Kindle's event1 Y max        */

/*
 * USB IDs: NOT set here. FunctionFS only provides the *interface*; the device
 * descriptor (idVendor/idProduct) is set by setup.sh in configfs:
 *   idVendor 0x1d6b (Linux Foundation), idProduct 0x0104 ("Multifunction
 *   Composite Gadget"), the pair the kernel docs use for configfs examples.
 * It is a test-only pair, deliberately NOT the Kindle's 1949:0324 (Windows
 * has that cached as a mass-storage device).
 */

/* ======================================================================== */
/* HID report descriptor  <<< THE ONE PLACE TO CHANGE THE DEVICE TYPE >>>   */
/* ======================================================================== */
/*
 * Round 8: TWO top-level collections with report IDs, so the PC sees two
 * HID mice on one interface and we can switch between them at any time
 * (no re-enumeration, no script or USB change):
 *
 * Report ID 1, absolute pointer ("Tablet" mode, synthetic, event), 6 bytes:
 *   byte 0: report ID 1
 *   byte 1: bit0 = button 1, bits 1..7 = 0
 *   byte 2-3: X, little endian, 0..32767
 *   byte 4-5: Y, little endian, 0..32767
 * Layout is the well-known "USB tablet" one (Mouse application collection
 * containing a Pointer physical collection, as used by QEMU's usb-tablet),
 * because Windows' mouhid driver handles that without extra drivers.
 *
 * Report ID 2, relative mouse ("Mousepad" mode), 6 bytes:
 *   byte 0: report ID 2
 *   byte 1: bit0 = button 1, bits 1..7 = 0
 *   byte 2-3: dX, little endian, signed, -32767..32767 (counts)
 *   byte 4-5: dY, likewise
 * Windows: two "HID-compliant mouse" devices under one USB device; both
 * drive the same system pointer. Button state is per device, so a button
 * pressed through one report ID is always released through the same ID.
 *
 * Report ID 3, pen digitizer ("Pen" mode, round 10), 8 bytes:
 *   byte 0: report ID 3
 *   byte 1: bit0 Tip Switch, bit1 Barrel Switch (round 11: set only by a
 *           barrel click, the plugin's "Right" button), bit2 In Range,
 *           bits 3..7 = 0
 *   byte 2-3: X 0..32767, byte 4-5: Y 0..32767 (little endian)
 *   byte 6-7: Tip Pressure 0..1023: PEN_PRESSURE while the tip is down,
 *             0 otherwise (the panel has no pressure; see PEN_PRESSURE)
 * A Digitizer page / Pen application collection with a Stylus physical
 * collection, carrying every usage Microsoft lists as mandatory for a
 * Windows pen ("Required HID top-level collections": X, Y, Tip, In Range,
 * Barrel Button) and the optional Tip Pressure. X/Y have logical, physical,
 * unit and unit exponent: 0..32767 over 4.120 x 5.493 inch (1236 x 1648 px
 * at 300 ppi), i.e. about 7950 / 5965 counts per inch (Windows wants
 * >= 150). NO feature reports (no certification blob, no latency mode), so
 * the host never asks us for one. Windows shows a "HID-compliant pen".
 * The pen block comes LAST and sets every global item it uses (usage page,
 * logical/physical min/max, unit, exponent, size, count), because globals
 * carry over from the collections before it (e.g. Logical Minimum -32767
 * from the relative mouse). The first two collections are byte for byte
 * those of round 8 (checked by tests/ffs_parse_check.c).
 */
#define REPORT_ID_ABS 1
#define REPORT_ID_REL 2
#define REPORT_ID_PEN 3
#define REL_REPORT_LEN 6
#define PEN_REPORT_LEN 8
#define REPORT_MAX 8                     /* buffer size for any report    */

/* pen report byte 1 */
#define PEN_TIP     0x01
#define PEN_BARREL  0x02                 /* round 11: set by a barrel click   */
#define PEN_INRANGE 0x04
/* Constant tip pressure while touching, of 0..1023. Windows reports
 * pressure 0 for a pen without a pressure usage, and pressure-aware brushes
 * (Krita, Photoshop, OneNote/Whiteboard pens) then draw their thinnest line
 * or nothing. Half scale gives the brush its normal width and is what
 * Microsoft asks of pressure-less tail-end erasers (50 % of max). */
#define PEN_PRESSURE 512
#define PEN_PRESSURE_MAX 1023
/* physical size in 1/1000 inch: 1236 / 300 and 1648 / 300 inch */
#define PEN_PHYS_X 4120
#define PEN_PHYS_Y 5493

/* the relative mouse collection, report ID 2 (both builds) */
#define REL_MOUSE_COLLECTION \
	0x05, 0x01,       /* Usage Page (Generic Desktop)                  */ \
	0x09, 0x02,       /* Usage (Mouse)                                 */ \
	0xA1, 0x01,       /* Collection (Application)                      */ \
	0x85, REPORT_ID_REL, /* Report ID (2)                              */ \
	0x09, 0x01,       /*   Usage (Pointer)                             */ \
	0xA1, 0x00,       /*   Collection (Physical)                       */ \
	0x05, 0x09,       /*     Usage Page (Button)                       */ \
	0x19, 0x01,       /*     Usage Minimum (Button 1)                  */ \
	0x29, 0x01,       /*     Usage Maximum (Button 1)                  */ \
	0x15, 0x00,       /*     Logical Minimum (0)                       */ \
	0x25, 0x01,       /*     Logical Maximum (1)                       */ \
	0x95, 0x01,       /*     Report Count (1)                          */ \
	0x75, 0x01,       /*     Report Size (1)                           */ \
	0x81, 0x02,       /*     Input (Data,Var,Abs)   -> button bit      */ \
	0x95, 0x01,       /*     Report Count (1)                          */ \
	0x75, 0x07,       /*     Report Size (7)                           */ \
	0x81, 0x03,       /*     Input (Const,Var,Abs)  -> 7 padding bits  */ \
	0x05, 0x01,       /*     Usage Page (Generic Desktop)              */ \
	0x09, 0x30,       /*     Usage (X)                                 */ \
	0x09, 0x31,       /*     Usage (Y)                                 */ \
	0x16, 0x01, 0x80, /*     Logical Minimum (-32767)                  */ \
	0x26, 0xFF, 0x7F, /*     Logical Maximum (32767)                   */ \
	0x75, 0x10,       /*     Report Size (16)                          */ \
	0x95, 0x02,       /*     Report Count (2)                          */ \
	0x81, 0x06,       /*     Input (Data,Var,Rel)   -> dX, dY          */ \
	0xC0,             /*   End Collection                              */ \
	0xC0              /* End Collection                                */

/* the pen digitizer collection, report ID 3 (round 10) */
#define PEN_COLLECTION \
	0x05, 0x0D,       /* Usage Page (Digitizer)                        */ \
	0x09, 0x02,       /* Usage (Pen)                                   */ \
	0xA1, 0x01,       /* Collection (Application)                      */ \
	0x85, REPORT_ID_PEN, /* Report ID (3)                              */ \
	0x09, 0x20,       /*   Usage (Stylus)                              */ \
	0xA1, 0x00,       /*   Collection (Physical)                       */ \
	0x09, 0x42,       /*     Usage (Tip Switch)        bit 0           */ \
	0x09, 0x44,       /*     Usage (Barrel Switch)     bit 1           */ \
	0x09, 0x32,       /*     Usage (In Range)          bit 2           */ \
	0x15, 0x00,       /*     Logical Minimum (0)                       */ \
	0x25, 0x01,       /*     Logical Maximum (1)                       */ \
	0x75, 0x01,       /*     Report Size (1)                           */ \
	0x95, 0x03,       /*     Report Count (3)                          */ \
	0x81, 0x02,       /*     Input (Data,Var,Abs)                      */ \
	0x95, 0x05,       /*     Report Count (5)                          */ \
	0x81, 0x03,       /*     Input (Const,Var,Abs)  -> 5 padding bits  */ \
	0x05, 0x01,       /*     Usage Page (Generic Desktop)              */ \
	0x15, 0x00,       /*     Logical Minimum (0)                       */ \
	0x26, 0xFF, 0x7F, /*     Logical Maximum (32767)                   */ \
	0x35, 0x00,       /*     Physical Minimum (0)                      */ \
	0x65, 0x13,       /*     Unit (English Linear: inch)               */ \
	0x55, 0x0D,       /*     Unit Exponent (-3) -> 1/1000 inch         */ \
	0x75, 0x10,       /*     Report Size (16)                          */ \
	0x95, 0x01,       /*     Report Count (1)                          */ \
	0x09, 0x30,       /*     Usage (X)                                 */ \
	0x46, PEN_PHYS_X & 0xFF, PEN_PHYS_X >> 8, /* Physical Maximum (4120) */ \
	0x81, 0x02,       /*     Input (Data,Var,Abs)   -> X               */ \
	0x09, 0x31,       /*     Usage (Y)                                 */ \
	0x46, PEN_PHYS_Y & 0xFF, PEN_PHYS_Y >> 8, /* Physical Maximum (5493) */ \
	0x81, 0x02,       /*     Input (Data,Var,Abs)   -> Y               */ \
	0x05, 0x0D,       /*     Usage Page (Digitizer)                    */ \
	0x09, 0x30,       /*     Usage (Tip Pressure)                      */ \
	0x26, PEN_PRESSURE_MAX & 0xFF, PEN_PRESSURE_MAX >> 8, /* Logical Max (1023) */ \
	0x45, 0x00,       /*     Physical Maximum (0): no physical unit    */ \
	0x65, 0x00,       /*     Unit (None)                               */ \
	0x55, 0x00,       /*     Unit Exponent (0)                         */ \
	0x81, 0x02,       /*     Input (Data,Var,Abs)   -> pressure        */ \
	0xC0,             /*   End Collection                              */ \
	0xC0              /* End Collection                                */

static const uint8_t hid_report_desc[] = {
	0x05, 0x01,       /* Usage Page (Generic Desktop)                  */
	0x09, 0x02,       /* Usage (Mouse)                                 */
	0xA1, 0x01,       /* Collection (Application)                      */
	0x85, REPORT_ID_ABS, /* Report ID (1)                              */
	0x09, 0x01,       /*   Usage (Pointer)                             */
	0xA1, 0x00,       /*   Collection (Physical)                       */
	0x05, 0x09,       /*     Usage Page (Button)                       */
	0x19, 0x01,       /*     Usage Minimum (Button 1)                  */
	0x29, 0x01,       /*     Usage Maximum (Button 1)                  */
	0x15, 0x00,       /*     Logical Minimum (0)                       */
	0x25, 0x01,       /*     Logical Maximum (1)                       */
	0x95, 0x01,       /*     Report Count (1)                          */
	0x75, 0x01,       /*     Report Size (1)                           */
	0x81, 0x02,       /*     Input (Data,Var,Abs)   -> button bit      */
	0x95, 0x01,       /*     Report Count (1)                          */
	0x75, 0x07,       /*     Report Size (7)                           */
	0x81, 0x03,       /*     Input (Const,Var,Abs)  -> 7 padding bits  */
	0x05, 0x01,       /*     Usage Page (Generic Desktop)              */
	0x09, 0x30,       /*     Usage (X)                                 */
	0x09, 0x31,       /*     Usage (Y)                                 */
	0x15, 0x00,       /*     Logical Minimum (0)                       */
	0x26, 0xFF, 0x7F, /*     Logical Maximum (32767)                   */
	0x75, 0x10,       /*     Report Size (16)                          */
	0x95, 0x02,       /*     Report Count (2)                          */
	0x81, 0x02,       /*     Input (Data,Var,Abs)   -> X, Y            */
	0xC0,             /*   End Collection                              */
	0xC0,             /* End Collection                                */
	REL_MOUSE_COLLECTION,
	PEN_COLLECTION,
};
#define REPORT_LEN 6      /* the absolute report (ID 1), ID byte included */

/* Build one absolute input report (report ID 1) from the current state
 * (down = button 1). */
static void make_report(uint8_t *r, int down, int x, int y)
{
	memset(r, 0, REPORT_LEN);
	r[0] = REPORT_ID_ABS;
	r[1] = down ? 0x01 : 0x00;
	r[2] = (uint8_t)(x & 0xFF);
	r[3] = (uint8_t)((x >> 8) & 0xFF);
	r[4] = (uint8_t)(y & 0xFF);
	r[5] = (uint8_t)((y >> 8) & 0xFF);
}

/* Build one pen report (report ID 3). flags: PEN_TIP / PEN_INRANGE;
 * pressure is PEN_PRESSURE while the tip is down, else 0. */
static void make_pen_report(uint8_t *r, int flags, int x, int y)
{
	int p = (flags & PEN_TIP) ? PEN_PRESSURE : 0;
	memset(r, 0, REPORT_MAX);
	r[0] = REPORT_ID_PEN;
	r[1] = (uint8_t)(flags & (PEN_TIP | PEN_BARREL | PEN_INRANGE));
	r[2] = (uint8_t)(x & 0xFF);
	r[3] = (uint8_t)((x >> 8) & 0xFF);
	r[4] = (uint8_t)(y & 0xFF);
	r[5] = (uint8_t)((y >> 8) & 0xFF);
	r[6] = (uint8_t)(p & 0xFF);
	r[7] = (uint8_t)((p >> 8) & 0xFF);
}

/* Clamp to the relative report range -32767..32767. */
static int rel_clamp(int64_t v)
{
	if (v > 32767) return 32767;
	if (v < -32767) return -32767;
	return (int)v;
}

/* Build one relative input report (report ID 2); dx, dy must be clamped. */
static void make_rel_report(uint8_t *r, int btn, int dx, int dy)
{
	memset(r, 0, REPORT_MAX);
	r[0] = REPORT_ID_REL;
	r[1] = btn ? 0x01 : 0x00;
	r[2] = (uint8_t)((unsigned)dx & 0xFF);
	r[3] = (uint8_t)(((unsigned)dx >> 8) & 0xFF);
	r[4] = (uint8_t)((unsigned)dy & 0xFF);
	r[5] = (uint8_t)(((unsigned)dy >> 8) & 0xFF);
}

static int report_len(const uint8_t *r)
{
	return r[0] == REPORT_ID_PEN ? PEN_REPORT_LEN : r[0] == REPORT_ID_REL ? REL_REPORT_LEN : REPORT_LEN;
}
static int report_btn(const uint8_t *r) { return r[1] & 1; }
/* report ID of a built report: 1, 2 or 3 (anything else counts as 1) */
static int report_id(const uint8_t *r)
{
	return r[0] == REPORT_ID_REL || r[0] == REPORT_ID_PEN ? r[0] : REPORT_ID_ABS;
}
/* the "button" state the host tracks per collection: button 1 for the
 * mice, tip + barrel + in-range for the pen (an edge = a change of this
 * value; round 11: the barrel too, so a barrel press is never coalesced) */
static int report_state(const uint8_t *r)
{
	return r[0] == REPORT_ID_PEN ? r[1] & (PEN_TIP | PEN_BARREL | PEN_INRANGE) : r[1] & 1;
}
static int rel_dx(const uint8_t *r) { return (int16_t)(uint16_t)(r[2] | r[3] << 8); }
static int rel_dy(const uint8_t *r) { return (int16_t)(uint16_t)(r[4] | r[5] << 8); }

/* ======================================================================== */
/* USB descriptor blobs for FunctionFS                                      */
/* ======================================================================== */
/*
 * Everything is written byte by byte in little endian so the bytes are the
 * same on the PC (where --dump-descriptors is checked) and on the Kindle.
 *
 * Layout of the descriptors blob (format checked against f_fs.c
 * __ffs_data_got_descs() / ffs_do_descs() / ffs_do_single_desc()):
 *
 *   le32 magic   = FUNCTIONFS_DESCRIPTORS_MAGIC_V2 (3)
 *   le32 length  = total blob length (must equal the write() length)
 *   le32 flags   = FUNCTIONFS_HAS_FS_DESC | FUNCTIONFS_HAS_HS_DESC (1|2)
 *   le32 fs_count = 3        (number of full-speed descriptors)
 *   le32 hs_count = 3        (number of high-speed descriptors)
 *   full-speed:  interface(9) + HID(9) + endpoint(7)   = 25 bytes
 *   high-speed:  interface(9) + HID(9) + endpoint(7)   = 25 bytes
 *   total = 12 + 4 + 4 + 25 + 25 = 70 bytes
 *
 * Rules from f_fs.c that this obeys:
 *   - interface descriptor length must be exactly 9
 *   - HID descriptor (type 0x21) length must be exactly
 *     sizeof(struct hid_descriptor) = 9 (one class descriptor entry)
 *   - endpoint descriptor length must be 7 (or 9 for audio)
 *   - endpoint address must have a non-zero number, and the address of the
 *     n-th endpoint must be the same for every speed (eps_addrmap check)
 *   - number of interfaces/endpoints must be the same for every speed
 *   - iInterface = 0, so no strings are needed (strings_count stays 0)
 */

#define EP_IN_ADDR       0x81   /* endpoint 1, direction IN (device -> PC)  */
#define EP_MAXPACKET     8      /* >= REPORT_LEN                            */
#define EP_INTERVAL_FS   4      /* full speed: 4 ms                         */
#define EP_INTERVAL_HS   6      /* high speed: 2^(6-1) = 32 uframes = 4 ms  */

static size_t put8(uint8_t *b, size_t o, unsigned v)  { b[o] = (uint8_t)v; return o + 1; }
static size_t put16(uint8_t *b, size_t o, unsigned v)
{
	b[o] = (uint8_t)(v & 0xFF); b[o + 1] = (uint8_t)((v >> 8) & 0xFF);
	return o + 2;
}
static size_t put32(uint8_t *b, size_t o, uint32_t v)
{
	b[o] = (uint8_t)v; b[o + 1] = (uint8_t)(v >> 8);
	b[o + 2] = (uint8_t)(v >> 16); b[o + 3] = (uint8_t)(v >> 24);
	return o + 4;
}

/* interface + HID + endpoint for one speed; returns new offset */
static size_t put_speed_descs(uint8_t *b, size_t o, unsigned interval)
{
	/* Interface descriptor (USB 2.0 spec 9.6.5), 9 bytes */
	o = put8(b, o, 9);                 /* bLength                            */
	o = put8(b, o, USB_DT_INTERFACE);  /* bDescriptorType = 4                */
	o = put8(b, o, 0);                 /* bInterfaceNumber (f_fs remaps it)  */
	o = put8(b, o, 0);                 /* bAlternateSetting                  */
	o = put8(b, o, 1);                 /* bNumEndpoints: one interrupt IN    */
	o = put8(b, o, 3);                 /* bInterfaceClass = HID              */
	o = put8(b, o, 0);                 /* bInterfaceSubClass: no boot proto  */
	o = put8(b, o, 0);                 /* bInterfaceProtocol: none           */
	o = put8(b, o, 0);                 /* iInterface: no string              */

	/* HID class descriptor (HID 1.11 spec 6.2.1), 9 bytes */
	o = put8(b, o, 9);                 /* bLength                            */
	o = put8(b, o, 0x21);              /* bDescriptorType = HID              */
	o = put16(b, o, 0x0111);           /* bcdHID = 1.11                      */
	o = put8(b, o, 0);                 /* bCountryCode: not localized        */
	o = put8(b, o, 1);                 /* bNumDescriptors                    */
	o = put8(b, o, 0x22);              /* bDescriptorType = Report           */
	o = put16(b, o, sizeof hid_report_desc); /* wDescriptorLength           */

	/* Endpoint descriptor (USB 2.0 spec 9.6.6), 7 bytes */
	o = put8(b, o, 7);                 /* bLength                            */
	o = put8(b, o, USB_DT_ENDPOINT);   /* bDescriptorType = 5                */
	o = put8(b, o, EP_IN_ADDR);        /* bEndpointAddress = 0x81            */
	o = put8(b, o, 0x03);              /* bmAttributes = interrupt           */
	o = put16(b, o, EP_MAXPACKET);     /* wMaxPacketSize                     */
	o = put8(b, o, interval);          /* bInterval                          */
	return o;
}

/* Fills buf (>= 128 bytes) with the descriptors blob; returns its length. */
static size_t build_descriptors(uint8_t *b)
{
	size_t o = 0;
	o = put32(b, o, FUNCTIONFS_DESCRIPTORS_MAGIC_V2);
	o = put32(b, o, 0);                /* length, patched below              */
	o = put32(b, o, FUNCTIONFS_HAS_FS_DESC | FUNCTIONFS_HAS_HS_DESC);
	o = put32(b, o, 3);                /* fs_count                           */
	o = put32(b, o, 3);                /* hs_count                           */
	o = put_speed_descs(b, o, EP_INTERVAL_FS);
	o = put_speed_descs(b, o, EP_INTERVAL_HS);
	put32(b, 4, (uint32_t)o);          /* patch total length                 */
	return o;
}

/*
 * Strings blob: header only, 0 strings, 0 languages (16 bytes). f_fs.c
 * __ffs_data_got_strings() accepts this because str_count and lang_count are
 * both zero and our descriptors reference no string (iInterface = 0).
 */
static size_t build_strings(uint8_t *b)
{
	size_t o = 0;
	o = put32(b, o, FUNCTIONFS_STRINGS_MAGIC);
	o = put32(b, o, 16);               /* length                             */
	o = put32(b, o, 0);                /* str_count                          */
	o = put32(b, o, 0);                /* lang_count                         */
	return o;
}

/* ======================================================================== */
/* Logging: stderr + /tmp/kusbtab.log (size capped)                         */
/* ======================================================================== */

static int log_fd = -1;

/* Monotonic milliseconds, 64-bit (a 32-bit long would wrap after 24.8 days). */
static int64_t now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

static void log_open(void)
{
	log_fd = open(LOG_PATH, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
}

static void logmsg(const char *fmt, ...)
{
	char line[512];
	int n;
	va_list ap;
	int64_t t = now_ms();

	n = snprintf(line, sizeof line, "[kusbtab %lld.%03d] ",
		     (long long)(t / 1000), (int)(t % 1000));
	va_start(ap, fmt);
	n += vsnprintf(line + n, sizeof line - (size_t)n, fmt, ap);
	va_end(ap);
	if (n > (int)sizeof line - 2)
		n = (int)sizeof line - 2;
	line[n++] = '\n';

	if (write(STDERR_FILENO, line, (size_t)n) < 0) { /* ignore */ }
	if (log_fd >= 0) {
		struct stat st;
		if (fstat(log_fd, &st) == 0 && st.st_size > LOG_MAX_BYTES) {
			if (ftruncate(log_fd, 0) == 0) {
				static const char m[] = "[kusbtab] (log truncated)\n";
				if (write(log_fd, m, sizeof m - 1) < 0) { /* ignore */ }
			}
		}
		if (write(log_fd, line, (size_t)n) < 0) { /* ignore */ }
	}
}

/* rate limit for repeated log lines: the first 5 occurrences, then every 60th */
static int log_this(unsigned count) { return count <= 5 || count % 60 == 0; }

/* ======================================================================== */
/* --dump-descriptors                                                       */
/* ======================================================================== */

static void hexdump(const char *name, const uint8_t *b, size_t n)
{
	size_t i;
	printf("%s: %zu bytes\n", name, n);
	for (i = 0; i < n; i++)
		printf("%02x%s", b[i], (i % 16 == 15 || i == n - 1) ? "\n" : " ");
}

static int dump_descriptors(void)
{
	uint8_t d[128], s[32], r[REPORT_MAX];
	size_t dl = build_descriptors(d), sl = build_strings(s);

	hexdump("descriptors_blob", d, dl);
	hexdump("strings_blob", s, sl);
	hexdump("hid_report_descriptor", hid_report_desc, sizeof hid_report_desc);
	make_report(r, 1, 0x1234, 0x5678);
	hexdump("example_report(down,x=0x1234,y=0x5678)", r, REPORT_LEN);
	make_rel_report(r, 1, -2, 300);
	hexdump("example_rel_report(down,dx=-2,dy=300)", r, REL_REPORT_LEN);
	make_pen_report(r, PEN_INRANGE | PEN_TIP, 0x1234, 0x5678);
	hexdump("example_pen_report(tip,inrange,x=0x1234,y=0x5678)", r, PEN_REPORT_LEN);
	printf("report_len: %d\n", REPORT_LEN);
	printf("rel_report_len: %d\n", REL_REPORT_LEN);
	printf("pen_report_len: %d\n", PEN_REPORT_LEN);
	printf("sizeof(struct usb_functionfs_event): %zu\n",
	       sizeof(struct usb_functionfs_event));
	printf("sizeof(struct input_event): %zu\n", sizeof(struct input_event));
	printf("fifo_record_len: %d\n", FIFO_REC_LEN);
	return 0;
}

/* ======================================================================== */
/* Touch input (event1, multitouch protocol B, slot 0 only)                 */
/* ======================================================================== */

struct axis { int min, max; };

struct touch {
	int fd;
	int evdev;                /* 1: fd is an evdev device (ioctls work);
				   * 0: FIFO source (no kernel state to ask)  */
	struct axis ax, ay;       /* raw ranges (EVIOCGABS or --touch-range)   */
	int nslots;               /* ABS_MT_SLOT max + 1                       */
	int cur_slot;             /* slot the next ABS_MT_* events refer to    */
	int down;                 /* slot 0 has a tracking id >= 0             */
	int raw_x, raw_y;         /* slot 0 raw position                       */
	int changed;              /* something changed since last SYN_REPORT   */
	int dropping;             /* after SYN_DROPPED until next SYN_REPORT   */
	int forced;               /* state was reset by a resync (not a real
				   * lift): --tap-click treats it as an abort */
	int ink;                  /* round 11: DRAW state of the last frame
				   * (FIFO only; 0 for event1)               */
	int frame_ink;            /* ink record seen in the frame being read  */
};

/* Orientation options */
static int opt_swap_xy, opt_invert_x, opt_invert_y;

/* raw value in [min,max] -> 0..32767, integer math, clamped */
static int scale(int v, struct axis a)
{
	int64_t span = (int64_t)a.max - a.min;
	int64_t r;
	if (span <= 0)
		return 0;
	r = ((int64_t)v - a.min) * HID_MAX / span;
	if (r < 0) r = 0;
	if (r > HID_MAX) r = HID_MAX;
	return (int)r;
}

static void touch_scaled(const struct touch *t, int *hx, int *hy)
{
	int x = scale(t->raw_x, t->ax), y = scale(t->raw_y, t->ay);
	if (opt_swap_xy) { int tmp = x; x = y; y = tmp; }
	if (opt_invert_x) x = HID_MAX - x;
	if (opt_invert_y) y = HID_MAX - y;
	*hx = x; *hy = y;
}

/* Read the current state of slot 0 from the kernel (start-up and after
 * SYN_DROPPED). EVIOCGMTSLOTS returns one value per slot for a given code. */
static void touch_resync(struct touch *t)
{
	struct { uint32_t code; int32_t v[16]; } req;
	struct input_absinfo ai;
	size_t sz = sizeof(uint32_t) + sizeof(int32_t) * (size_t)t->nslots;

	t->forced = 1;
	if (!t->evdev) {
		/* FIFO source: there is no kernel state to read back. After a
		 * desync we do not know whether the finger is down: lift the
		 * pen (safe). The writer sends the full slot-0 state in every
		 * frame, so the next good frame puts it down again. */
		t->down = 0;
		t->cur_slot = 0;
		t->changed = 1;
		return;
	}
	if (ioctl(t->fd, EVIOCGABS(ABS_MT_SLOT), &ai) == 0)
		t->cur_slot = ai.value;
	req.code = ABS_MT_TRACKING_ID;
	if (ioctl(t->fd, EVIOCGMTSLOTS(sz), &req) == 0)
		t->down = req.v[0] >= 0;
	req.code = ABS_MT_POSITION_X;
	if (ioctl(t->fd, EVIOCGMTSLOTS(sz), &req) == 0)
		t->raw_x = req.v[0];
	req.code = ABS_MT_POSITION_Y;
	if (ioctl(t->fd, EVIOCGMTSLOTS(sz), &req) == 0)
		t->raw_y = req.v[0];
	t->changed = 1;
}

static int touch_open(struct touch *t, const char *path)
{
	struct input_absinfo ai;
	memset(t, 0, sizeof *t);
	/* NOTE: no EVIOCGRAB in v1. KOReader keeps receiving the touches too. */
	t->fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
	if (t->fd < 0) {
		logmsg("cannot open touch device %s: %s", path, strerror(errno));
		return -1;
	}
	t->evdev = 1;
	if (ioctl(t->fd, EVIOCGABS(ABS_MT_POSITION_X), &ai) < 0) {
		logmsg("EVIOCGABS(ABS_MT_POSITION_X) failed on %s: %s", path, strerror(errno));
		return -1;
	}
	t->ax.min = ai.minimum; t->ax.max = ai.maximum;
	if (ioctl(t->fd, EVIOCGABS(ABS_MT_POSITION_Y), &ai) < 0) {
		logmsg("EVIOCGABS(ABS_MT_POSITION_Y) failed on %s: %s", path, strerror(errno));
		return -1;
	}
	t->ay.min = ai.minimum; t->ay.max = ai.maximum;
	t->nslots = 1;
	if (ioctl(t->fd, EVIOCGABS(ABS_MT_SLOT), &ai) == 0 && ai.maximum >= 0)
		t->nslots = ai.maximum + 1;
	if (t->nslots > 16) t->nslots = 16;
	if (t->ax.max <= t->ax.min || t->ay.max <= t->ay.min) {
		logmsg("bad axis range X %d..%d Y %d..%d", t->ax.min, t->ax.max,
		       t->ay.min, t->ay.max);
		return -1;
	}
	logmsg("touch %s: X %d..%d  Y %d..%d  slots %d", path,
	       t->ax.min, t->ax.max, t->ay.min, t->ay.max, t->nslots);
	touch_resync(t);
	return 0;
}

/*
 * Feed one input_event. Returns 1 when a SYN_REPORT closes a frame in which
 * slot 0 changed (caller should then send a report), else 0.
 */
static int touch_event(struct touch *t, const struct input_event *e)
{
	if (e->type == EV_SYN && e->code == SYN_DROPPED) {
		t->dropping = 1;              /* kernel buffer overflowed         */
		return 0;
	}
	if (e->type == EV_SYN && e->code == SYN_REPORT) {
		if (t->dropping) {            /* resync from kernel state         */
			t->dropping = 0;
			touch_resync(t);
		}
		/* round 11: DRAW is a level carried by every frame (a frame
		 * without an ink record means "no ink"); a change alone is a
		 * frame to report */
		if (t->frame_ink != t->ink) {
			t->ink = t->frame_ink;
			t->changed = 1;
		}
		t->frame_ink = 0;
		if (t->changed) {
			t->changed = 0;
			return 1;
		}
		return 0;
	}
	if (t->dropping || e->type != EV_ABS)
		return 0;

	switch (e->code) {
	case ABS_MT_SLOT:
		t->cur_slot = e->value;
		break;
	case ABS_MT_TRACKING_ID:      /* >= 0: finger down, -1: finger up    */
		if (t->cur_slot == 0) {
			int d = e->value >= 0;
			if (d != t->down) { t->down = d; t->changed = 1; }
		}
		break;
	case ABS_MT_POSITION_X:
		if (t->cur_slot == 0) { t->raw_x = e->value; t->changed = 1; }
		break;
	case ABS_MT_POSITION_Y:
		if (t->cur_slot == 0) { t->raw_y = e->value; t->changed = 1; }
		break;
	}
	return 0;
}

/* ======================================================================== */
/* FIFO touch source (--touch-src PATH)                                     */
/* ======================================================================== */
/*
 * Why: KOReader grabs /dev/input/event1 (EVIOCGRAB in koreader-base's input
 * library), so nobody else sees the touches. A KOReader plugin will forward
 * them into a FIFO instead.
 *
 * Wire format: a stream of 16-byte records, byte for byte the armhf
 * struct input_event (little endian):
 *     u32 tv_sec, u32 tv_usec, u16 type, u16 code, s32 value
 * Each record is converted to a native struct input_event and fed to the
 * SAME touch_event() parser as event1 (slot 0 only, protocol B). The
 * timestamp is not used, but it should be the real (non-zero) ev.time:
 * with zero timestamps a stream shifted by 8 bytes would decode as valid
 * SYN_REPORTs (see the empty-frame rule below). The writer must send whole
 * frames (all events up to and including SYN_REPORT) in ONE write() of at
 * most PIPE_BUF (4096) bytes, so each frame arrives atomically, and every
 * frame should carry the full slot-0 state: ABS_MT_SLOT 0,
 * ABS_MT_TRACKING_ID (id, or -1 = up), ABS_MT_POSITION_X,
 * ABS_MT_POSITION_Y, SYN_REPORT. A finger held still produces no evdev
 * events at all, so the writer must repeat the last frame while the finger
 * is down (plugin rule: after every forwarded frame arm a one-shot 50 ms
 * timer; if it fires with the finger down, resend the last frame and re-arm;
 * cancel on pen-up). After FIFO_SILENCE_MS (500 ms) of silence with the pen
 * down we lift the pen (frames may have been dropped).
 *
 * Accepted records (fifo_decode; anything else is garbage):
 *   EV_SYN  SYN_REPORT, SYN_DROPPED, SYN_MT_REPORT (ignored), value 0 only
 *   EV_ABS  ABS_MT_SLOT 0..63, ABS_MT_TRACKING_ID -1..65535,
 *           ABS_MT_POSITION_X/Y and ABS_X/Y (ignored) |value| <= 2^20,
 *           the other ABS_MT codes 0x30..0x3d (TOUCH/WIDTH_MAJOR/MINOR,
 *           ORIENTATION, TOOL_TYPE, BLOB_ID, PRESSURE, DISTANCE,
 *           TOOL_X/Y; ignored) |value| <= 2^20
 *   EV_KEY  BTN_TOUCH, BTN_TOOL_FINGER (ignored), value 0 or 1
 *   EV_MSC  MSC_TIMESTAMP (ignored)
 *   EV_MSC  MSC_RAW with value 0x4B54000m (FIFO_CTL_MAGIC | m): MODE CONTROL
 *           record (round 8). m = 1 Tablet (absolute), 2 Mousepad
 *           (relative), 3 Pen (digitizer, round 10); any other m =
 *           Mousepad. Bits 8..15: Mousepad speed. The plugin sends it as its
 *           own frame (MSC_RAW record + SYN_REPORT, one write) right after
 *           it opens the FIFO. Applied at once (only with --tap-click; else
 *           accepted and ignored). A new writer starts in Mousepad
 *           (MODE_DEFAULT) until it sends one. Any other MSC_RAW value is
 *           garbage.
 *   and tv_usec < 1000000.
 * A SYN_REPORT with no other record since the previous one (an EMPTY
 * frame) is garbage too: evdev never produces one (input core drops it)
 * and our writer always sends the full state. Ignored records DO count:
 * a frame of only ignored records (e.g. a pressure-only change of a
 * finger held still) is a valid, harmless no-op frame. It is neither
 * garbage (which would lift the pen mid-stroke) nor a pen change, and
 * like every valid record it refreshes the silence watchdog (the writer
 * is alive and aligned).
 *
 * Robustness (the reader must not trust the writer):
 *   - partial records are buffered and reassembled across reads;
 *   - on garbage (a record that is not accepted, or an empty frame) the
 *     stream is misaligned: lift the pen at once, throw away the partial
 *     record AND every byte up to the next read() that returns EAGAIN.
 *     The FIFO is then empty, and since the writer writes whole frames
 *     atomically, the next byte starts a frame: we are aligned again and
 *     the next complete frame is applied (no slide-by-one search that can
 *     lock onto a false alignment). The discard state survives across
 *     poll() rounds until that EAGAIN; the FIFO is never closed for it
 *     (a reopen would give the writer EPIPE, and it stops then);
 *   - an incomplete record that waits longer than FIFO_PARTIAL_MS is
 *     dropped (whole frames are written atomically, so a stuck fragment
 *     means a broken writer); the pen is lifted. The FIFO is empty at
 *     that moment, so no discard is needed.
 *
 * Path safety: the FIFO is made with mkfifo under umask 077 (mode 0600, no
 * chmod that could follow a symlink), opened with O_NOFOLLOW, and the open
 * fd must be a FIFO owned by our euid (fstat), else it is refused. A failing
 * reopen is retried once a second, logged at most every 30 s, and after
 * FIFO_OPEN_MAX_FAILS (60, about a minute) in a row the FIFO is given up
 * with a final log line: touches are no longer read, USB stays up (unplug
 * or restore.sh ends the session as usual).
 *
 * Writer exit (read() returns 0 / POLLHUP): pen up if it was down, forget
 * any partial record, then CLOSE AND REOPEN the FIFO (O_RDONLY|O_NONBLOCK).
 * Choice, and why not the "hold an O_RDWR dummy writer" trick: with a dummy
 * writer we could never see the writer die, so a stroke cut by a crash
 * would only end after the silence watchdog. With reopen we lift the pen at
 * once. A fresh non-blocking reader does NOT get POLLHUP until a writer has
 * come (fs/pipe.c in the device kernel: fifo_open sets f_version =
 * w_counter, pipe_poll reports POLLHUP only if f_version != w_counter), so
 * the reopened FIFO is quiet in poll() and there is no busy loop. Fallback
 * if a kernel behaves differently: a POLLHUP within 100 ms of a reopen with
 * no data leaves the FIFO out of poll() for FIFO_HUP_BACKOFF_MS.
 * Writer exit NEVER tears down USB.
 * (We only close/reopen after the writer has gone, so a writer that keeps
 * ONE fd open for the whole session never sees EPIPE from us. For the
 * writer, EPIPE or ENXIO means "kusbtab is gone": close the fd and stop.)
 */

/* Read a small text file into buf (NUL terminated). Returns bytes read or -1. */
static ssize_t read_small(const char *path, char *buf, size_t len)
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
	return n;
}

struct fifo_rx {
	uint8_t part[FIFO_REC_LEN];  /* bytes of the record being assembled   */
	size_t have;                 /* 0..15                                 */
	int64_t part_since;          /* when the first byte of it arrived     */
	int64_t last_rx;             /* when the last valid record arrived    */
	unsigned events;             /* records since the last SYN_REPORT     */
	int discard;                 /* garbage seen: drop bytes until EAGAIN */
	unsigned bad;                /* garbage detections (resyncs)          */
	unsigned discarded;          /* bytes thrown away while resyncing     */
	unsigned dropped;            /* stale partial records dropped         */
	unsigned ctl;                /* mode control records seen             */
	unsigned cmds;               /* round 11: ink/click/barrel/range records */
	int def_xmax, def_ymax;      /* round 11: --touch-range, restored when a
				      * writer goes away or sends a mode record */
};

/* Mode control (round 8). MODE_DEFAULT applies to every new FIFO writer
 * until it sends a control record, and to unknown mode values. */
#define MODE_TABLET  1
#define MODE_MOUSE   2
#define MODE_PEN     3                   /* round 10 */
#define MODE_DEFAULT MODE_MOUSE
static int fifo_ctl_mode(int32_t v)
{
	int m = v & 0xFF;
	return m == MODE_TABLET || m == MODE_PEN ? m : MODE_MOUSE;
}
/* Bits 8..15 of the control value: Mousepad speed in steps of 10 %
 * (10 = 1x). Returns the gain in percent, 0 if the writer sent none. */
static int fifo_ctl_gain(int32_t v)
{
	int g = ((v >> 8) & 0xFF) * 10;
	if (!g)
		return 0;
	return g < 30 ? 30 : g > 1000 ? 1000 : g;
}
/* gain from the last control record; 0 = use --mouse-gain */
static int fifo_gain;
static const char *mode_name(int m)
{
	return m == MODE_TABLET ? "tablet" : m == MODE_PEN ? "pen" : "mousepad";
}
/* called for every control record and (with MODE_DEFAULT) when a writer
 * goes away; set by the normal run and the selftest */
static void (*fifo_ctl_hook)(int mode);
/* round 11: a one-shot command (CTL_CLICK, CTL_BARREL), in stream order */
static void (*fifo_cmd_hook)(int cmd);

/* round 11: what a control value is. Returns the command byte for the
 * ink/click/barrel/range commands, 0 for a mode record. */
static int fifo_ctl_cmd(int32_t v)
{
	int m = v & 0xFF;
	if (m == CTL_INK_OFF || m == CTL_INK_ON || m == CTL_CLICK || m == CTL_BARREL ||
	    (m >= CTL_RANGE_X && m <= CTL_RANGE_Y + 7))
		return m;
	return 0;
}
/* the range a CTL_RANGE_X/Y record carries: (mm & 7) << 8 | ss */
static int fifo_ctl_range(int32_t v)
{
	return ((v & 0x07) << 8) | ((v >> 8) & 0xFF);
}

static uint32_t get_le32(const uint8_t *b)
{
	return (uint32_t)b[0] | (uint32_t)b[1] << 8 | (uint32_t)b[2] << 16 | (uint32_t)b[3] << 24;
}
static unsigned get_le16(const uint8_t *b) { return (unsigned)b[0] | (unsigned)b[1] << 8; }

/* Decode one 16-byte wire record. Returns 0 if it is an accepted event
 * (the list is in the comment above), -1 if it is garbage. */
static int fifo_decode(const uint8_t *b, struct input_event *e)
{
	uint32_t usec = get_le32(b + 4);
	unsigned type = get_le16(b + 8), code = get_le16(b + 10);
	int32_t v = (int32_t)get_le32(b + 12);
	int ok = 0;

	if (usec >= 1000000)
		return -1;
	switch (type) {
	case EV_SYN:
		ok = v == 0 && (code == SYN_REPORT || code == SYN_DROPPED ||
				code == SYN_MT_REPORT);
		break;
	case EV_ABS:
		switch (code) {
		case ABS_MT_SLOT:        ok = v >= 0 && v <= 63; break;
		case ABS_MT_TRACKING_ID: ok = v >= -1 && v <= 65535; break;
		case ABS_MT_POSITION_X:
		case ABS_MT_POSITION_Y:
		case ABS_X:
		case ABS_Y:              ok = v >= -FIFO_POS_LIMIT && v <= FIFO_POS_LIMIT; break;
		default:
			/* the other MT codes 0x30..0x3d (touch/width major/minor,
			 * orientation, tool type, blob id, pressure, distance,
			 * tool x/y): accepted and ignored, same value bound */
			ok = code >= ABS_MT_TOUCH_MAJOR && code <= ABS_MT_TOOL_Y &&
			     v >= -FIFO_POS_LIMIT && v <= FIFO_POS_LIMIT;
			break;
		}
		break;
	case EV_KEY:
		ok = (code == BTN_TOUCH || code == BTN_TOOL_FINGER) && (v == 0 || v == 1);
		break;
	case EV_MSC:
		/* MSC_RAW only as our mode control record (magic checked) */
		ok = code == MSC_TIMESTAMP ||
		     (code == MSC_RAW && ((uint32_t)v & 0xFFFF0000u) == FIFO_CTL_MAGIC);
		break;
	}
	if (!ok)
		return -1;
	memset(e, 0, sizeof *e);
	e->type = (uint16_t)type;
	e->code = (uint16_t)code;
	e->value = v;
	return 0;
}

/* Forget the parser state and lift the pen. Returns 1 if the pen was down
 * (the caller then sends a pen-up). */
static int fifo_reset(struct fifo_rx *rx, struct touch *t)
{
	int was_down = t->down;
	rx->have = 0;
	rx->events = 0;
	t->dropping = 0;
	t->cur_slot = 0;
	t->changed = 0;
	t->down = 0;
	t->ink = 0;                       /* round 11: no ink after a reset */
	t->frame_ink = 0;
	return was_down;
}

/* Garbage in the stream: pen up now, then discard everything up to the
 * next EAGAIN (fifo_drained), which is a frame boundary. */
static void fifo_garbage(struct fifo_rx *rx, struct touch *t,
			 void (*frame)(struct touch *, const char *))
{
	rx->bad++;
	rx->discard = 1;
	if (fifo_reset(rx, t) && frame)
		frame(t, "FIFO garbage/misaligned: pen up, resync");
}

/*
 * Feed n bytes from the FIFO. For every SYN_REPORT that closes a frame in
 * which slot 0 changed, frame(t, NULL) is called (and frame(t, why) for a
 * forced pen-up). Pure apart from the callback (unit-tested by
 * tests/logic_check.c). Call fifo_drained() when read() says EAGAIN.
 */
static void fifo_feed(struct fifo_rx *rx, struct touch *t, const uint8_t *d,
		      size_t n, int64_t now, void (*frame)(struct touch *, const char *))
{
	size_t i;
	for (i = 0; i < n; i++) {
		struct input_event e;
		if (rx->discard) {            /* resyncing: wait for EAGAIN */
			rx->discarded += (unsigned)(n - i);
			return;
		}
		if (rx->have == 0)
			rx->part_since = now;
		rx->part[rx->have++] = d[i];
		if (rx->have < FIFO_REC_LEN)
			continue;
		if (fifo_decode(rx->part, &e) != 0) {
			rx->discarded += FIFO_REC_LEN;
			fifo_garbage(rx, t, frame);
			continue;
		}
		rx->have = 0;
		if (e.type == EV_SYN && e.code == SYN_REPORT) {
			if (rx->events == 0) {    /* empty frame: misaligned */
				rx->discarded += FIFO_REC_LEN;
				fifo_garbage(rx, t, frame);
				continue;
			}
			rx->events = 0;
		} else {
			rx->events++;
		}
		rx->last_rx = now;
		if (e.type == EV_MSC && e.code == MSC_RAW) {
			int cmd = fifo_ctl_cmd(e.value);
			if (cmd == CTL_INK_OFF || cmd == CTL_INK_ON) {
				/* level for THIS frame (applied at its SYN_REPORT) */
				rx->cmds++;
				t->frame_ink = cmd == CTL_INK_ON;
				continue;
			}
			if (cmd == CTL_CLICK || cmd == CTL_BARREL) {
				rx->cmds++;
				if (fifo_cmd_hook)
					fifo_cmd_hook(cmd);
				continue;
			}
			if (cmd) {                /* CTL_RANGE_X / CTL_RANGE_Y */
				int r = fifo_ctl_range(e.value);
				rx->cmds++;
				if (r >= RANGE_MIN) {
					if (cmd < CTL_RANGE_Y)
						t->ax.max = r;
					else
						t->ay.max = r;
					t->ax.min = t->ay.min = 0;
				}
				continue;
			}
			/* mode control record: applied at once, in stream order;
			 * the touch range goes back to the default (a range
			 * record after it sets the new mode's area) */
			rx->ctl++;
			if (rx->def_xmax > 0 && rx->def_ymax > 0) {
				t->ax.max = rx->def_xmax;
				t->ay.max = rx->def_ymax;
			}
			fifo_gain = fifo_ctl_gain(e.value);
			if (fifo_ctl_hook) {
				fifo_ctl_hook(fifo_ctl_mode(e.value));
				/* round 11 (review D1): the hook ended the gesture;
				 * the finger and DRAW are forgotten too, so this
				 * frame's SYN (no ink record = ink 0) does not turn
				 * a still-down finger into a NEW contact whose lift
				 * is then a tap. (No hook = no --tap-click: the
				 * finger state is kept, as before.) */
				t->down = 0;
				t->ink = 0;
				t->frame_ink = 0;
			}
			continue;
		}
		if (touch_event(t, &e) && frame)
			frame(t, NULL);
	}
}

/* read() returned EAGAIN: the FIFO is empty, so the next byte starts a
 * frame. Ends a discard. Returns 1 if a discard ended (resynced). */
static int fifo_drained(struct fifo_rx *rx)
{
	if (!rx->discard)
		return 0;
	rx->discard = 0;
	rx->have = 0;
	rx->events = 0;
	return 1;
}

/* Drop an incomplete record that waited too long (the FIFO is empty now, so
 * no discard is needed). Lifts the pen. Returns 1 if dropped. */
static int fifo_partial_expire(struct fifo_rx *rx, struct touch *t, int64_t now,
			       void (*frame)(struct touch *, const char *))
{
	if (rx->have == 0 || now - rx->part_since < FIFO_PARTIAL_MS)
		return 0;
	rx->dropped++;
	if (fifo_reset(rx, t) && frame)
		frame(t, "stale partial FIFO record dropped: pen up");
	return 1;
}

/* Silence watchdog: 1 if the pen is down and nothing came for 500 ms. */
static int fifo_silence_expired(int down, int64_t last_rx, int64_t now)
{
	return down && now - last_rx >= FIFO_SILENCE_MS;
}

/* The writer went away (read() == 0 / POLLHUP): forget partial input, an
 * unfinished discard and the parser state. Returns 1 if the pen was down
 * (send a pen-up report). */
static int fifo_hangup(struct fifo_rx *rx, struct touch *t)
{
	rx->discard = 0;
	if (rx->def_xmax > 0 && rx->def_ymax > 0) {   /* round 11 */
		t->ax.max = rx->def_xmax;
		t->ay.max = rx->def_ymax;
	}
	return fifo_reset(rx, t);
}

/* Everything about the FIFO except the parser state (which is in struct
 * touch, fd included: t->fd is the FIFO's read fd, -1 while closed). */
struct fifo_src {
	const char *path;
	int created;                 /* we made it: unlink it on exit         */
	struct fifo_rx rx;
	int64_t opened_at;           /* last (re)open                         */
	int got_data;                /* data read since that open             */
	int64_t skip_until;          /* left out of poll() until then         */
	unsigned hangups;            /* for rate-limited logging              */
	unsigned open_fails;         /* failed (re)opens in a row             */
	int64_t last_open_log;       /* when a failed open was last logged    */
	int disabled;                /* gave up after FIFO_OPEN_MAX_FAILS     */
};

/* create the FIFO: refuse if PATH exists and is not a FIFO (lstat: a
 * symlink is refused too), remove a stale FIFO, mkfifo 0600 under umask
 * 077 (no chmod: chmod follows symlinks, and protected_symlinks is 0 on
 * the Kindle). */
static int fifo_create(struct fifo_src *f)
{
	struct stat st;
	mode_t old;
	int r;
	if (lstat(f->path, &st) == 0) {
		if (!S_ISFIFO(st.st_mode)) {
			logmsg("refusing: %s exists and is not a FIFO", f->path);
			return -1;
		}
		if (unlink(f->path) < 0) {
			logmsg("cannot remove stale FIFO %s: %s", f->path, strerror(errno));
			return -1;
		}
		logmsg("removed stale FIFO %s", f->path);
	} else if (errno != ENOENT) {
		logmsg("lstat %s: %s", f->path, strerror(errno));
		return -1;
	}
	old = umask(077);
	r = mkfifo(f->path, 0600);
	umask(old);
	if (r < 0) {
		logmsg("mkfifo %s: %s", f->path, strerror(errno));
		return -1;
	}
	f->created = 1;
	return 0;
}

/* remove the FIFO we created (only if the path still is a FIFO of ours) */
static void fifo_remove(struct fifo_src *f)
{
	struct stat st;
	if (!f->created)
		return;
	if (lstat(f->path, &st) == 0 && S_ISFIFO(st.st_mode) && st.st_uid == geteuid()) {
		if (unlink(f->path) == 0)
			logmsg("removed FIFO %s", f->path);
	}
	f->created = 0;
}

/* A (re)open failed at `now`: schedule the next try in FIFO_HUP_BACKOFF_MS,
 * give up after FIFO_OPEN_MAX_FAILS in a row. Returns 1 if this failure
 * should be logged (the first one, then at most every FIFO_OPEN_LOG_MS).
 * Pure apart from f (unit-tested). */
static int fifo_open_failed(struct fifo_src *f, int64_t now)
{
	int log = 0;
	f->open_fails++;
	f->skip_until = now + FIFO_HUP_BACKOFF_MS;
	if (f->open_fails == 1 || now - f->last_open_log >= FIFO_OPEN_LOG_MS) {
		f->last_open_log = now;
		log = 1;
	}
	if (f->open_fails >= FIFO_OPEN_MAX_FAILS)
		f->disabled = 1;
	return log;
}

/* open the FIFO for reading: O_NOFOLLOW, and the fd must be a FIFO owned
 * by our euid (else refused). On failure t->fd stays -1. */
static int fifo_open(struct fifo_src *f, struct touch *t, int64_t now)
{
	struct stat st;
	const char *why = NULL;
	int fd = open(f->path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);

	t->fd = -1;
	if (fd < 0)
		why = errno == ELOOP ? "is a symlink (refused)" : strerror(errno);
	else if (fstat(fd, &st) < 0)
		why = strerror(errno);
	else if (!S_ISFIFO(st.st_mode))
		why = "is not a FIFO (refused)";
	else if (st.st_uid != geteuid())
		why = "is owned by another user (refused)";
	if (why) {
		if (fd >= 0)
			close(fd);
		if (fifo_open_failed(f, now))
			logmsg("open FIFO %s: %s (failure %u in a row; retry every %d ms, logged at most every %d s)",
			       f->path, why, f->open_fails, FIFO_HUP_BACKOFF_MS, FIFO_OPEN_LOG_MS / 1000);
		if (f->disabled)
			logmsg("FIFO %s: giving up after %u failed opens; touches are no longer read. USB stays up: unplug or run restore.sh to end",
			       f->path, f->open_fails);
		return -1;
	}
	t->fd = fd;
	f->open_fails = 0;
	f->opened_at = now;
	f->got_data = 0;
	return 0;
}

/* Set up a touch struct for the FIFO and create + open the FIFO. */
static int fifo_start(struct fifo_src *f, struct touch *t, int xmax, int ymax)
{
	memset(t, 0, sizeof *t);
	t->fd = -1;
	t->evdev = 0;
	t->ax.min = 0; t->ax.max = xmax;
	t->ay.min = 0; t->ay.max = ymax;
	f->rx.def_xmax = xmax;
	f->rx.def_ymax = ymax;
	t->nslots = 1;
	if (fifo_create(f) < 0 || fifo_open(f, t, now_ms()) < 0)
		return -1;
	f->rx.last_rx = now_ms();
	logmsg("touch FIFO %s: X 0..%d  Y 0..%d (16-byte armhf input_event records)",
	       f->path, xmax, ymax);
	return 0;
}

/* writer gone: pen up if needed, then close and reopen (see above) */
static void fifo_on_hangup(struct fifo_src *f, struct touch *t, int64_t now,
			   void (*emit)(struct touch *, const char *))
{
	int quick = !f->got_data && now - f->opened_at < 100;
	if (fifo_hangup(&f->rx, t) && emit)
		emit(t, "FIFO writer gone");
	if (fifo_ctl_hook)                  /* the next writer starts in the default mode */
		fifo_ctl_hook(MODE_DEFAULT);
	f->hangups++;
	if (f->hangups <= 5 || f->hangups % 60 == 0)
		logmsg("FIFO writer closed (hangup %u); pen is up; reopening %s",
		       f->hangups, f->path);
	if (t->fd >= 0)
		close(t->fd);
	t->fd = -1;
	/* a failed reopen schedules its own retry (fifo_open_failed) */
	if (fifo_open(f, t, now) == 0 && quick) {
		/* POLLHUP right after a reopen (unexpected kernel
		 * behaviour): do not spin */
		f->skip_until = now + FIFO_HUP_BACKOFF_MS;
		logmsg("FIFO: POLLHUP again right after reopen; FIFO left out of poll for %d ms",
		       FIFO_HUP_BACKOFF_MS);
	}
}

/* poll() said something about the FIFO fd */
static void fifo_service(struct fifo_src *f, struct touch *t, short revents,
			 void (*emit)(struct touch *, const char *))
{
	int64_t now = now_ms();
	int loops;

	if (!(revents & POLLIN)) {
		/* never read() without POLLIN: with no writer read() returns
		 * 0, which would look like a hangup */
		if (revents & (POLLHUP | POLLERR))
			fifo_on_hangup(f, t, now, emit);
		else if (revents & POLLNVAL)
			fifo_on_hangup(f, t, now, emit);
		return;
	}
	for (loops = 0; loops < 16 && t->fd >= 0; loops++) {
		uint8_t buf[4096];
		ssize_t n = read(t->fd, buf, sizeof buf);
		if (n > 0) {
			f->got_data = 1;
			fifo_feed(&f->rx, t, buf, (size_t)n, now, emit);
			continue;
		}
		if (n == 0) {
			fifo_on_hangup(f, t, now, emit);
			return;
		}
		if (errno == EAGAIN) {
			/* FIFO empty: a frame boundary; ends a resync discard */
			if (fifo_drained(&f->rx) && log_this(f->rx.bad))
				logmsg("FIFO: garbage/misaligned data, resynced at a drain boundary (resync %u, %u bytes discarded so far)",
				       f->rx.bad, f->rx.discarded);
			return;
		}
		if (errno == EINTR)
			return;
		logmsg("read FIFO %s: %s", f->path, strerror(errno));
		fifo_on_hangup(f, t, now, emit);
		return;
	}
}

/* timers: silence watchdog and stale partial record */
static void fifo_timers(struct fifo_src *f, struct touch *t, int64_t now,
			void (*emit)(struct touch *, const char *))
{
	fifo_partial_expire(&f->rx, t, now, emit);
	if (fifo_silence_expired(t->down, f->rx.last_rx, now)) {
		char why[64];
		t->down = 0;
		snprintf(why, sizeof why, "silence watchdog (no FIFO record for %d ms)",
			 FIFO_SILENCE_MS);
		if (emit)
			emit(t, why);
	}
}

/* shorten a poll() timeout so the FIFO timers fire on time */
static int fifo_timeout(const struct fifo_src *f, const struct touch *t,
			int64_t now, int timeout)
{
	int64_t due = -1;
	if (t->down)
		due = f->rx.last_rx + FIFO_SILENCE_MS;
	if (f->rx.have && (due < 0 || f->rx.part_since + FIFO_PARTIAL_MS < due))
		due = f->rx.part_since + FIFO_PARTIAL_MS;
	/* a given-up FIFO has no retry timer (else: 1 ms busy loop) */
	if (!f->disabled && (t->fd < 0 || now < f->skip_until)) {
		if (due < 0 || f->skip_until < due)
			due = f->skip_until;
	}
	if (due >= 0) {
		int64_t left = due - now;
		if (left < 1) left = 1;
		if (left < timeout) timeout = (int)left;
	}
	return timeout;
}

/* ======================================================================== */
/* --tap-click: tap = click, sliding only moves; Tablet / Mousepad (round 8) */
/* and Pen (round 10, no tap logic: see pen_frame)                          */
/* ======================================================================== */
/*
 * Without --tap-click a finger on the panel IS button 1 (legacy). With it,
 * every frame goes through this state machine (pure, explicit `now`; unit
 * tested in tests/logic_check.c):
 *
 *   - finger down: the button stays UP. Tablet: the pointer follows the
 *     finger (absolute, report ID 1). Mousepad: landing does not move the
 *     pointer; sliding moves it by the finger delta (relative, ID 2).
 *   - TAP: contact shorter than TAP_MAX_MS (250 ms) and never further than
 *     TAP_SLOP (25 raw units) from where it landed. On lift: button down,
 *     then button up TAP_CLICK_MS (50 ms) later, both at the landing point
 *     (Tablet); in Mousepad the pointer did not move during the tap
 *     (motion of a tap candidate is held back and discarded on a tap).
 *   - DOUBLE TAP: a new contact landing within DTAP_GAP_MS (400 ms) of a
 *     tap's lift and within DTAP_SLOP (60 units) of that tap is clicked at
 *     the FIRST tap's point if it is a tap too (chains: triple click).
 *   - TAP-DRAG: such a contact that moves/holds beyond the tap limits
 *     presses the button at its landing point and holds it until lift
 *     (text selection, drawing). Held-back Mousepad motion follows the
 *     press.
 *   - a contact outside the window that moves or holds: pointer only.
 *   - ABORTS (watchdog, writer gone, garbage, stale partial, SYN_DROPPED
 *     resync, mode change): never a click; a held button is released;
 *     a click in progress is finished; the double-tap window is closed.
 *   - while a click's 50 ms hold runs, position updates of a new contact
 *     are not sent (they would turn the click into a micro-drag); a lift,
 *     a classification (move/drag) or an abort ends the hold early.
 * Times are arrival times (now_ms), not the records' timestamps.
 */
enum { TAP_IDLE, TAP_CAND, TAP_MOVE, TAP_DRAG, TAP_INK };   /* TAP_INK: round 11 */

struct tap_out {
	void (*abs)(int btn, int hx, int hy, const char *why);   /* Tablet  */
	void (*rel_btn)(int btn, const char *why);                /* Mousepad */
	void (*rel_move)(int dx, int dy);                         /* Mousepad */
	/* Pen (round 10): the new pen state; flags = PEN_TIP|PEN_INRANGE. A
	 * change of flags is an edge (ordered), else a position update. */
	void (*pen)(int flags, int hx, int hy, const char *why);
};

struct tap {
	int rel;                     /* 1 = Mousepad (relative)              */
	int pen;                     /* 1 = Pen (digitizer); rel is 0 then    */
	int pflags;                  /* pen state as last output              */
	int phx, phy;                /* pen position as last output           */
	unsigned strokes;            /* pen strokes ended by a real lift      */
	int gain;                    /* Mousepad gain, counts/raw unit x100   */
	int state;                   /* TAP_*                                 */
	int btn;                     /* button 1 as last output               */
	int fdown;                   /* finger down (last frame)              */
	int64_t t_down;              /* contact start                         */
	int x0, y0, hx0, hy0;        /* landing point: raw and scaled         */
	int64_t maxd2;               /* max squared distance from landing     */
	int dbl;                     /* contact began in the double-tap window */
	int px, py;                  /* previous raw position (Mousepad)      */
	int hx, hy;                  /* latest scaled position                */
	int win;                     /* double-tap window open                */
	int64_t t_lift;              /* lift time of the last tap             */
	int ax, ay, hax, hay;        /* last tap's click point (raw, scaled)  */
	int up_pending;              /* click release scheduled               */
	int64_t up_at;
	int uhx, uhy;
	int64_t remx, remy;          /* Mousepad sub-count remainders (Q8)    */
	int heldx, heldy;            /* Mousepad motion held for a tap candidate */
	unsigned clicks, dclicks, drags, aborts;
	/* round 11 */
	int ink;                     /* DRAW level of the last frame          */
	int pcand;                   /* Pen: this contact may still be a tap  */
	int pseen;                   /* Pen: phx/phy were ever set            */
	unsigned inks, bclicks;      /* ink presses; Left/barrel button clicks */
};

static void tap_init(struct tap *tp, int rel, int gain)
{
	memset(tp, 0, sizeof *tp);
	tp->rel = rel;
	tp->gain = gain;
}

static void tap_emit(struct tap *tp, const struct tap_out *o, int btn, int hx, int hy,
		     const char *why)
{
	if (tp->rel) {
		if (btn != tp->btn)
			o->rel_btn(btn, why);
	} else {
		o->abs(btn, hx, hy, why);
	}
	tp->btn = btn;
}

/* finish a click whose release is scheduled */
static void tap_release(struct tap *tp, const struct tap_out *o)
{
	if (!tp->up_pending)
		return;
	tp->up_pending = 0;
	tap_emit(tp, o, 0, tp->uhx, tp->uhy, "click: button up");
}

/* raw finger delta -> relative counts (gain, sub-count
 * remainders kept). Orientation options apply as for absolute positions. */
static void tap_rel_counts(struct tap *tp, int dx, int dy, int *cx, int *cy)
{
	int64_t s;
	if (opt_swap_xy) { int tmp = dx; dx = dy; dy = tmp; }
	if (opt_invert_x) dx = -dx;
	if (opt_invert_y) dy = -dy;
	s = (int64_t)tp->gain * 256 / 100;   /* Q8 */
	tp->remx += (int64_t)dx * s;
	tp->remy += (int64_t)dy * s;
	*cx = (int)(tp->remx / 256);          /* truncates toward zero */
	*cy = (int)(tp->remy / 256);
	tp->remx -= (int64_t)*cx * 256;
	tp->remy -= (int64_t)*cy * 256;
}

static void tap_flush_held(struct tap *tp, const struct tap_out *o)
{
	if (tp->rel && (tp->heldx || tp->heldy))
		o->rel_move(tp->heldx, tp->heldy);
	tp->heldx = tp->heldy = 0;
}

/* a tap candidate that moved/held too much becomes a move or a drag */
static void tap_classify(struct tap *tp, const struct tap_out *o, int64_t now)
{
	if (tp->state != TAP_CAND)
		return;
	if (now - tp->t_down < TAP_MAX_MS && tp->maxd2 < (int64_t)TAP_SLOP * TAP_SLOP)
		return;
	tap_release(tp, o);                  /* end a click hold first */
	if (tp->dbl) {
		tp->state = TAP_DRAG;
		tp->drags++;
		tap_emit(tp, o, 1, tp->hx0, tp->hy0, "tap-drag: button down");
	} else {
		tp->state = TAP_MOVE;
	}
	tap_flush_held(tp, o);
}

/*
 * Pen mode. Round 11 ("hover pen"): a finger on the pad is the pen HOVERING
 * (in range, tip up); the tip goes down only while DRAW is active (the ink
 * level of each frame), or for a quick tap (pen tap = click). Sequencing
 * (Microsoft's pen rules: a report with the tip clear, and then one with
 * in-range clear, carries the LAST position reported before):
 *   new contact: IN RANGE at the landing point (then TIP DOWN there if ink)
 *   move:        position update with the current flags (coalesced)
 *   ink on/off:  TIP DOWN / TIP UP at the current position (an earlier
 *                position goes out first with the old flags)
 *   lift:        tip down: TIP UP at the last tip-down position, then OUT;
 *                a tap (< TAP_MAX_MS, < TAP_SLOP, no ink at any time): TIP
 *                DOWN at the last hover position, TIP UP TAP_CLICK_MS later,
 *                then OUT; else OUT at the last position
 *   barrel click (CTL_BARREL, the plugin's "Right"): IN RANGE (if out) at
 *                the last position, BARREL, BARREL+TIP; TAP_CLICK_MS later
 *                TIP UP, BARREL UP, then OUT unless a finger is on the pad
 *                (Windows: barrel + tip contact = right click). Ignored
 *                while the tip is down for ink.
 * Every abort (watchdog, writer gone, garbage, stale partial, resync, mode
 * change) lifts the tip and the barrel and takes the pen out of range, so
 * the pen can never stay down, pressed or hovering.
 */
static void pen_out(struct tap *tp, const struct tap_out *o, int flags, int hx, int hy,
		    const char *why)
{
	tp->pflags = flags;
	tp->phx = hx; tp->phy = hy;
	tp->pseen = 1;
	o->pen(flags, hx, hy, why);
}

static void pen_lift(struct tap *tp, const struct tap_out *o, const char *why)
{
	if (tp->pflags & (PEN_TIP | PEN_BARREL)) {
		pen_out(tp, o, PEN_INRANGE, tp->phx, tp->phy, why);
		why = NULL;
	}
	if (tp->pflags & PEN_INRANGE)
		pen_out(tp, o, 0, tp->phx, tp->phy, why ? why : "out of range");
}

/* end a pen tap's or a barrel click's TAP_CLICK_MS hold: tip up, barrel
 * up, and out of range unless a finger is on the pad */
static void pen_release_hold(struct tap *tp, const struct tap_out *o)
{
	if (!tp->up_pending)
		return;
	tp->up_pending = 0;
	if (tp->pflags & PEN_TIP)
		pen_out(tp, o, tp->pflags & ~PEN_TIP, tp->phx, tp->phy, "click: tip up");
	if (tp->pflags & PEN_BARREL)
		pen_out(tp, o, tp->pflags & ~PEN_BARREL, tp->phx, tp->phy, "barrel up");
	if (!tp->fdown && tp->pflags)
		pen_out(tp, o, 0, tp->phx, tp->phy, "out of range");
}

static void pen_frame(struct tap *tp, const struct tap_out *o, int down, int rx, int ry,
		      int hx, int hy, int ink, int64_t now, const char *abort_why)
{
	int64_t ddx, ddy, d2;

	tp->px = rx; tp->py = ry;
	if (abort_why) {
		tp->up_pending = 0;
		if (tp->pflags)
			tp->aborts++;
		pen_lift(tp, o, abort_why);
		tp->fdown = 0;
		tp->ink = 0;
		tp->pcand = 0;
		return;
	}
	if (!down) {
		if (!tp->fdown) {                /* up while up: nothing */
			tp->ink = ink;
			return;
		}
		tp->fdown = 0;
		ddx = rx - tp->x0; ddy = ry - tp->y0;
		d2 = ddx * ddx + ddy * ddy;
		if (d2 > tp->maxd2)
			tp->maxd2 = d2;
		if (tp->up_pending) {
			/* a barrel click is held: its release takes the pen out */
		} else if (tp->pflags & PEN_TIP) {
			/* the stroke ends where the finger left */
			if (hx != tp->phx || hy != tp->phy)
				pen_out(tp, o, tp->pflags, hx, hy, NULL);
			tp->strokes++;
			pen_lift(tp, o, "lift: tip up");
		} else if (tp->pcand && now - tp->t_down < TAP_MAX_MS &&
			   tp->maxd2 < (int64_t)TAP_SLOP * TAP_SLOP) {
			/* pen tap: tip down at the last hover position */
			pen_out(tp, o, PEN_INRANGE | PEN_TIP, tp->phx, tp->phy, "pen tap: tip down");
			tp->clicks++;
			tp->up_pending = 1;
			tp->up_at = now + TAP_CLICK_MS;
		} else {
			if (tp->pflags && (hx != tp->phx || hy != tp->phy))
				pen_out(tp, o, tp->pflags, hx, hy, NULL);
			pen_lift(tp, o, "lift: out of range");
		}
		tp->ink = ink;
		tp->pcand = 0;
		return;
	}
	if (!tp->fdown) {                        /* a new contact */
		tp->fdown = 1;
		pen_release_hold(tp, o);         /* a click still held ends now */
		tp->t_down = now;
		tp->x0 = rx; tp->y0 = ry;
		tp->maxd2 = 0;
		tp->pcand = !ink;
		pen_out(tp, o, PEN_INRANGE, hx, hy, (tp->pflags & PEN_INRANGE) ? NULL : "in range");
		if (ink)
			pen_out(tp, o, PEN_INRANGE | PEN_TIP, hx, hy, "ink: tip down");
		tp->ink = ink;
		return;
	}
	/* move, keepalive or ink change of the current contact */
	ddx = rx - tp->x0; ddy = ry - tp->y0;
	d2 = ddx * ddx + ddy * ddy;
	if (d2 > tp->maxd2)
		tp->maxd2 = d2;
	if (ink != tp->ink) {
		pen_release_hold(tp, o);
		tp->pcand = 0;
		if (hx != tp->phx || hy != tp->phy)
			pen_out(tp, o, tp->pflags, hx, hy, NULL);
		if (ink) {
			pen_out(tp, o, PEN_INRANGE | PEN_TIP, hx, hy, "ink: tip down");
		} else if (tp->pflags & PEN_TIP) {
			tp->strokes++;
			pen_out(tp, o, PEN_INRANGE, hx, hy, "ink off: tip up");
		}
		tp->ink = ink;
		return;
	}
	if (!tp->up_pending && (hx != tp->phx || hy != tp->phy))
		pen_out(tp, o, tp->pflags, hx, hy, NULL);
}

/* barrel click (CTL_BARREL). Returns 1 if done, 0 if ignored. */
static int pen_barrel(struct tap *tp, const struct tap_out *o, int64_t now)
{
	if ((tp->pflags & PEN_TIP) && !tp->up_pending)
		return 0;                        /* inking: ignored */
	pen_release_hold(tp, o);
	if (!tp->pseen) {                        /* never placed: the middle */
		tp->phx = HID_MAX / 2;
		tp->phy = HID_MAX / 2;
	}
	if (!(tp->pflags & PEN_INRANGE))
		pen_out(tp, o, PEN_INRANGE, tp->phx, tp->phy, "in range");
	pen_out(tp, o, PEN_INRANGE | PEN_BARREL, tp->phx, tp->phy, "barrel down");
	pen_out(tp, o, PEN_INRANGE | PEN_BARREL | PEN_TIP, tp->phx, tp->phy, "barrel click: tip down");
	tp->up_pending = 1;
	tp->up_at = now + TAP_CLICK_MS;
	tp->pcand = 0;
	tp->bclicks++;
	return 1;
}

/* "Left" button (CTL_CLICK) in the mouse modes: one click where the pointer
 * is. Ignored while the button is down (ink, tap-drag, a click's hold).
 * Returns 1 if done, 0 if ignored. */
static int tap_click_cmd(struct tap *tp, const struct tap_out *o, int64_t now)
{
	if (tp->btn || tp->up_pending)
		return 0;
	if (tp->state == TAP_CAND) {             /* that contact is no tap now */
		tp->state = TAP_MOVE;
		tap_flush_held(tp, o);
	}
	tap_emit(tp, o, 1, tp->hx, tp->hy, "Left button: click (button down)");
	tp->up_pending = 1;
	tp->up_at = now + TAP_CLICK_MS;
	tp->uhx = tp->hx; tp->uhy = tp->hy;
	tp->win = 0;
	tp->bclicks++;
	return 1;
}

/* a one-shot command from the FIFO; returns 1 if acted on */
static int tap_cmd(struct tap *tp, const struct tap_out *o, int cmd, int64_t now)
{
	if (cmd == CTL_CLICK)
		return tp->pen ? 0 : tap_click_cmd(tp, o, now);
	if (cmd == CTL_BARREL)
		return tp->pen ? pen_barrel(tp, o, now) : 0;
	return 0;
}

/*
 * One touch frame. down/rx/ry: finger state and raw position; hx/hy: the
 * scaled position; ink: the frame's DRAW level (round 11; button 1 / pen
 * tip held while the finger is down and ink is on); abort_why: non-NULL for
 * a forced lift (never a click; ink is cleared).
 */
static void tap_frame_ink(struct tap *tp, const struct tap_out *o, int down, int rx, int ry,
			  int hx, int hy, int ink, int64_t now, const char *abort_why)
{
	int was = tp->fdown;
	int64_t ddx, ddy, d2;

	tp->hx = hx;
	tp->hy = hy;
	if (tp->pen) {                       /* Pen: see pen_frame */
		pen_frame(tp, o, down, rx, ry, hx, hy, ink, now, abort_why);
		return;
	}
	tp->fdown = down;
	if (abort_why) {
		tap_release(tp, o);
		if (was || tp->btn)
			tp->aborts++;
		tap_emit(tp, o, 0, hx, hy, tp->btn ? abort_why : NULL);
		tp->state = TAP_IDLE;
		tp->win = 0;
		tp->fdown = 0;
		tp->heldx = tp->heldy = 0;
		tp->ink = 0;
		return;
	}
	if (down && !was) {                  /* a new contact */
		tp->t_down = now;
		tp->x0 = rx; tp->y0 = ry; tp->hx0 = hx; tp->hy0 = hy;
		tp->px = rx; tp->py = ry;
		tp->maxd2 = 0;
		tp->heldx = tp->heldy = 0;
		tp->remx = tp->remy = 0;
		tp->ink = ink;
		if (ink) {                   /* DRAW active: press at once */
			tap_release(tp, o);
			tp->state = TAP_INK;
			tp->dbl = 0;
			tp->win = 0;
			tp->inks++;
			tap_emit(tp, o, 1, hx, hy, "ink: button down");
			return;
		}
		tp->state = TAP_CAND;
		ddx = rx - tp->ax; ddy = ry - tp->ay;
		tp->dbl = tp->win && now - tp->t_lift <= DTAP_GAP_MS &&
			  ddx * ddx + ddy * ddy <= (int64_t)DTAP_SLOP * DTAP_SLOP;
		tp->win = 0;
		if (!tp->up_pending)
			tap_emit(tp, o, 0, hx, hy, NULL);
		return;
	}
	if (!down && !was) {                 /* up while up: nothing */
		tp->ink = ink;
		return;
	}

	/* move, keepalive, ink change or lift of the current contact */
	ddx = rx - tp->x0; ddy = ry - tp->y0;
	d2 = ddx * ddx + ddy * ddy;
	if (d2 > tp->maxd2)
		tp->maxd2 = d2;
	if (tp->rel && (rx != tp->px || ry != tp->py)) {
		int cx, cy;
		tap_rel_counts(tp, rx - tp->px, ry - tp->py, &cx, &cy);
		if (tp->state == TAP_CAND) {
			tp->heldx += cx;
			tp->heldy += cy;
		} else if (cx || cy) {
			o->rel_move(cx, cy);
		}
	}
	tp->px = rx; tp->py = ry;
	if (down && ink != tp->ink) {        /* DRAW pressed / released */
		tap_release(tp, o);          /* end a click hold first */
		if (ink) {
			if (tp->state == TAP_CAND)
				tap_flush_held(tp, o);   /* motion before the press */
			tp->state = TAP_INK;
			tp->dbl = 0;
			tp->win = 0;
			tp->inks++;
			if (!tp->btn)
				tap_emit(tp, o, 1, hx, hy, "ink: button down");
			else
				tap_emit(tp, o, 1, hx, hy, NULL);
		} else if (tp->state == TAP_INK) {
			tap_emit(tp, o, 0, hx, hy, "ink off: button up");
			tp->state = TAP_MOVE;
		} else {
			tap_emit(tp, o, tp->btn, hx, hy, NULL);
		}
		tp->ink = ink;
		return;
	}
	tp->ink = ink;
	tap_classify(tp, o, now);
	if (down) {
		if (!tp->up_pending)
			tap_emit(tp, o, tp->btn, hx, hy, NULL);
		return;
	}

	/* lift */
	if (tp->state == TAP_CAND) {         /* still a tap: click */
		int cx, cy;
		tap_release(tp, o);
		if (tp->dbl) {
			cx = tp->hax; cy = tp->hay;  /* at the first tap's point */
			tp->dclicks++;
		} else {
			cx = tp->hx0; cy = tp->hy0;
			tp->ax = tp->x0; tp->ay = tp->y0;
			tp->hax = tp->hx0; tp->hay = tp->hy0;
		}
		tp->clicks++;
		tp->heldx = tp->heldy = 0;       /* Mousepad: a tap does not move */
		tap_emit(tp, o, 0, cx, cy, NULL);
		tap_emit(tp, o, 1, cx, cy, tp->dbl ? "double tap: click (button down)" : "tap: click (button down)");
		tp->up_pending = 1;
		tp->up_at = now + TAP_CLICK_MS;
		tp->uhx = cx; tp->uhy = cy;
		tp->win = 1;
		tp->t_lift = now;
		tp->state = TAP_IDLE;
		return;
	}
	tap_release(tp, o);
	tap_emit(tp, o, 0, hx, hy, tp->btn ? (tp->state == TAP_INK ? "ink: lift, button up" : "drag end: button up") : NULL);
	tp->state = TAP_IDLE;
	tp->win = 0;
}

/* round-8..10 interface: a frame without ink */
static void tap_frame(struct tap *tp, const struct tap_out *o, int down, int rx, int ry,
		      int hx, int hy, int64_t now, const char *abort_why)
{
	tap_frame_ink(tp, o, down, rx, ry, hx, hy, 0, now, abort_why);
}

/* timer: release a click when its 50 ms are over */
static void tap_tick(struct tap *tp, const struct tap_out *o, int64_t now)
{
	if (!tp->up_pending || now < tp->up_at)
		return;
	if (tp->pen) {                       /* pen tap / barrel click */
		pen_release_hold(tp, o);
		if (tp->fdown && (tp->hx != tp->phx || tp->hy != tp->phy))
			pen_out(tp, o, tp->pflags, tp->hx, tp->hy, NULL);
		return;
	}
	tap_release(tp, o);
	if (tp->fdown)                       /* a new contact waited for this */
		tap_emit(tp, o, tp->btn, tp->hx, tp->hy, NULL);
}

/* when tap_tick must run next (-1 = no timer) */
static int64_t tap_due(const struct tap *tp)
{
	return tp->up_pending ? tp->up_at : -1;
}

/* shorten a poll() timeout for tap_tick */
static int tap_timeout(const struct tap *tp, int64_t now, int timeout)
{
	int64_t due = tap_due(tp);
	if (due >= 0) {
		int64_t left = due - now;
		if (left < 0) left = 0;
		if (left < timeout) timeout = (int)left;
	}
	return timeout;
}

/* switch Tablet/Mousepad/Pen: everything is released in the OLD mode first
 * (a held button up, a click finished; the pen tip up, then out of range).
 * Round 11: a mode record for the SAME mode also aborts the gesture (the
 * plugin sends one right before its final lift, so a short touch cut off by
 * EXIT or suspend is not taken for a tap = click); with no contact it does
 * nothing. */
static void tap_set_pmode(struct tap *tp, const struct tap_out *o, int mode)
{
	int rel = mode == MODE_MOUSE, pen = mode == MODE_PEN;
	tap_frame(tp, o, 0, tp->px, tp->py, tp->hx, tp->hy, 0,
		  (tp->rel == rel && tp->pen == pen) ? "mode record" : "mode change");
	tp->rel = rel;
	tp->pen = pen;
}

/* round-8 interface: Mousepad (rel = 1) or Tablet (rel = 0) */
__attribute__((unused))
static void tap_set_mode(struct tap *tp, const struct tap_out *o, int rel)
{
	tap_set_pmode(tp, o, rel ? MODE_MOUSE : MODE_TABLET);
}

/* ======================================================================== */
/* Synthetic mode (--synthetic): no touch source at all                     */
/* ======================================================================== */
/*
 * Pure function of the time since start: the pointer runs around a square
 * with corners (8191,8191) (24575,8191) (24575,24575) (8191,24575), 2 s per
 * side, in 50 ms steps (410 units = 1.25% of the range per step). The
 * button is down for 300 ms every click_every_s seconds (first click at
 * t = click_every_s, never if 0). While the button is down the square's
 * clock is paused, so a click is a click in place (not a drag) and the
 * motion continues smoothly afterwards. Returns the side 0..3 (a new side =
 * the pointer just passed a corner).
 */
static int synth_at(int64_t t_ms, int click_every_s, int *down, int *x, int *y)
{
	int64_t q, tt, lap, into, d;
	int side;
	if (t_ms < 0)
		t_ms = 0;
	q = t_ms - t_ms % SYN_STEP_MS;
	tt = q;
	*down = 0;
	if (click_every_s > 0) {
		int64_t period = (int64_t)click_every_s * 1000;   /* >= 1000 > 300 */
		int64_t k = q / period, phase = q % period;
		if (k >= 1) {
			*down = phase < SYN_CLICK_MS;
			tt = q - (k - 1) * SYN_CLICK_MS -
			     (phase < SYN_CLICK_MS ? phase : SYN_CLICK_MS);
		}
	}
	lap = tt % (4 * SYN_SIDE_MS);
	side = (int)(lap / SYN_SIDE_MS);
	into = lap % SYN_SIDE_MS;
	d = into * (SYN_HI - SYN_LO) / SYN_SIDE_MS;
	switch (side) {
	case 0:  *x = SYN_LO + (int)d; *y = SYN_LO; break;
	case 1:  *x = SYN_HI; *y = SYN_LO + (int)d; break;
	case 2:  *x = SYN_HI - (int)d; *y = SYN_HI; break;
	default: *x = SYN_LO; *y = SYN_HI - (int)d; break;
	}
	return side;
}

/* ms until the next 50 ms step of the generator */
static int synth_next_step_ms(int64_t t_ms)
{
	if (t_ms < 0)
		return 1;
	return (int)(SYN_STEP_MS - t_ms % SYN_STEP_MS);
}

/* log corners and clicks (low rate: one line per 2 s side + 2 per click) */
static void synth_log(int side, int down, int x, int y)
{
	static int last_side = -1, last_down = -1;
	if (side != last_side) {
		logmsg("synthetic: corner, side %d starts at hid(%d,%d)", side, x, y);
		last_side = side;
	}
	if (down != last_down) {
		if (last_down != -1 || down)
			logmsg("synthetic: click %s at hid(%d,%d)", down ? "down" : "up", x, y);
		last_down = down;
	}
}

/* ======================================================================== */
/* --exit-if-gone NAME: is a process NAME running? (no fork, reads /proc)   */
/* ======================================================================== */
/*
 * Why not just "is there any process NAME": KOReader's main process
 * (comm reader.lua, cmdline "./luajit ./reader.lua", parent
 * "/bin/sh /var/tmp/koreader.sh") has forked children with the SAME comm
 * and cmdline (seen on the Kindle: 28280 <- 28285 <- 28286). If the main
 * process dies, an orphaned child keeps the name, and a name-only check
 * would never fire.
 *
 * So, at start (gone_find_parent): find a live process NAME whose parent
 * is NOT itself a NAME process (same match rule) and record that parent
 * pid P (on the Kindle: koreader.sh). Refuse if there is none, if P <= 1
 * (an orphan cannot be the root), or if the roots have different parents
 * (ambiguous). Afterwards (gone_count) only live (non-zombie) NAME
 * processes whose PPid == P count. An orphaned child is reparented (to
 * pid 1 or a subreaper), so it no longer counts; if P itself dies, the
 * main process is reparented too and does not count either (restore while
 * KOReader runs is the normal, safe state).
 *
 * KOReader restart (reader.lua exits 85, koreader.sh loops and starts a
 * new reader.lua under the SAME parent P): P stays fixed, so the new
 * process counts. The check runs once a second and needs two misses in a
 * row (gone_update), so a restart gap shorter than 1 s can never trigger
 * a restore, a gap of 2 s or more always does, and a gap between 1 and 2 s
 * may or may not (depends on where the checks fall).
 *
 * NAME matches like busybox pidof: /proc/<pid>/comm equals NAME (truncated
 * to 15 characters, the kernel's TASK_COMM_LEN - 1), or the basename of
 * argv[0] or argv[1] equals NAME (covers "luajit ./reader.lua" as well as
 * a script started through its #! line, whose comm is the script name).
 * The argv[1] rule is skipped when argv[0] is a tool that takes a name as
 * argument (pidof, grep, ps, ...; proc_is_name_tool), so "pidof reader.lua"
 * run from an ssh shell is not a second root. At start a scan that is not
 * clear (none, unreadable, ambiguous) is repeated once after 1 s
 * (gone_start_scan); only the second result counts.
 * State and PPid come from /proc/<pid>/stat, parsed after the LAST ')'
 * (comm may contain spaces and parentheses).
 *
 * Test hook: KUSBTAB_PROCROOT=dir makes these functions (and only these)
 * read dir instead of /proc. It is IGNORED (with a warning) whenever
 * /lib/modules/4.9.77-lab126 exists, i.e. on the Kindle (see main()).
 */
static const char *proc_root = "/proc";

static ssize_t proc_read(const char *pid, const char *file, char *buf, size_t len)
{
	char path[600];
	snprintf(path, sizeof path, "%s/%s/%s", proc_root, pid, file);
	return read_small(path, buf, len);
}

/* state letter and PPid of <pid> from its stat file. 0 ok, -1 not readable */
static int proc_stat(const char *pid, char *state, int *ppid)
{
	char buf[512];
	const char *p;
	ssize_t n = proc_read(pid, "stat", buf, sizeof buf);
	if (n <= 0)
		return -1;
	p = strrchr(buf, ')');                /* the LAST ')' ends comm */
	if (!p || sscanf(p + 1, " %c %d", state, ppid) != 2)
		return -1;
	return 0;
}

/*
 * Tools that take a process or file NAME as their first argument. For these
 * the argv[1] rule is skipped, so a transient "pidof reader.lua" or
 * "grep reader.lua x" run from another shell is not taken for a second
 * reader.lua (it made the start check refuse as "ambiguous"). Their comm /
 * argv[0] never equals NAME anyway. Interpreters (sh, luajit, busybox) are
 * deliberately NOT listed: "/bin/sh /path/NAME" and "luajit ./reader.lua"
 * must still match.
 */
static int proc_is_name_tool(const char *argv0)
{
	static const char *const tools[] = {
		"grep", "egrep", "fgrep", "pidof", "pgrep", "pkill", "killall",
		"ps", "cat", "head", "tail", "less", "more", "ls", "strings",
		"md5sum", "sha256sum", "file", "vi", "strace",
	};
	const char *b = strrchr(argv0, '/');
	size_t i;
	b = b ? b + 1 : argv0;
	for (i = 0; i < sizeof tools / sizeof tools[0]; i++)
		if (strcmp(b, tools[i]) == 0)
			return 1;
	return 0;
}

/* does <pid> carry NAME (comm, or basename of argv[0]/argv[1])? */
static int proc_name_match(const char *pid, const char *name)
{
	char buf[512], want[16];
	ssize_t n;
	int arg;
	size_t off = 0;

	snprintf(want, sizeof want, "%s", name);
	n = proc_read(pid, "comm", buf, sizeof buf);
	if (n > 0) {
		while (n > 0 && buf[n - 1] == '\n')
			buf[--n] = 0;
		if (strcmp(buf, want) == 0)
			return 1;
	}
	n = proc_read(pid, "cmdline", buf, sizeof buf);
	for (arg = 0; arg < 2 && n > 0 && off < (size_t)n; arg++) {
		const char *a = buf + off;
		const char *b = strrchr(a, '/');
		if (strcmp(b ? b + 1 : a, name) == 0)
			return 1;
		if (arg == 0 && proc_is_name_tool(a))
			break;            /* "pidof NAME", "grep NAME": not NAME */
		off += strlen(a) + 1;
	}
	return 0;
}

/* a live (not zombie/dead) NAME process; fills *ppid. 1 yes, 0 no */
static int proc_live_match(const char *pid, const char *name, int *ppid)
{
	char st;
	if (!proc_name_match(pid, name) || proc_stat(pid, &st, ppid) < 0)
		return 0;
	return st != 'Z' && st != 'X' && st != 'x';
}

static int proc_is_pid(const char *s)
{
	if (*s < '1' || *s > '9')
		return 0;
	while (*s >= '0' && *s <= '9')
		s++;
	return *s == 0;
}

/*
 * At start: find the parent P of the root NAME process (see above).
 * Returns 1 (P in *parent), 0 no root found, -1 /proc unreadable,
 * -2 ambiguous (roots under different parents).
 */
static int gone_find_parent(const char *name, int *parent)
{
	DIR *d = opendir(proc_root);
	struct dirent *de;
	int found = 0, ambiguous = 0;

	if (!d)
		return -1;
	while ((de = readdir(d)) != NULL) {
		char pp[16], pst;
		int ppid, pppid;
		if (!proc_is_pid(de->d_name) || !proc_live_match(de->d_name, name, &ppid))
			continue;
		if (ppid <= 1)
			continue;             /* orphan (or init's child): not a root */
		snprintf(pp, sizeof pp, "%d", ppid);
		if (proc_stat(pp, &pst, &pppid) < 0)
			continue;             /* parent vanished: racing, skip */
		if (proc_name_match(pp, name))
			continue;             /* a forked child of a NAME process */
		if (found && found != ppid)
			ambiguous = 1;
		found = ppid;
	}
	closedir(d);
	if (ambiguous)
		return -2;
	if (!found)
		return 0;
	*parent = found;
	return 1;
}

/*
 * The start check: gone_find_parent(), and if that does not give a clear
 * answer (0 none, -1 /proc unreadable, -2 ambiguous) wait once and scan
 * again. The second scan's result is final. The wait covers a KOReader
 * restart gap and a transient same-named process started from another
 * shell (a tool the name-tool list does not know).
 */
static int gone_start_scan(const char *name, int *parent)
{
	int r = gone_find_parent(name, parent);
	if (r != 1) {
		struct timespec ts = { 1, 0 };
		while (nanosleep(&ts, &ts) < 0 && errno == EINTR)
			;
		r = gone_find_parent(name, parent);
	}
	return r;
}

/* Afterwards: number of live NAME processes whose PPid is `parent`, or -1
 * if /proc cannot be read. */
static int gone_count(const char *name, int parent)
{
	DIR *d = opendir(proc_root);
	struct dirent *de;
	int count = 0;

	if (!d)
		return -1;
	while ((de = readdir(d)) != NULL) {
		int ppid;
		if (proc_is_pid(de->d_name) && proc_live_match(de->d_name, name, &ppid) &&
		    ppid == parent)
			count++;
	}
	closedir(d);
	return count;
}

/* Two misses in a row (about 2 s) before we act: a single odd /proc read
 * must not tear the gadget down. err (-1) changes nothing. Returns 1 when
 * the process is to be considered gone. */
static int gone_update(int *misses, int found)
{
	if (found > 0)
		*misses = 0;
	else if (found == 0)
		(*misses)++;
	return *misses >= 2;
}

/* ======================================================================== */
/* Signals                                                                  */
/* ======================================================================== */

static volatile sig_atomic_t stop_signal;

static void on_stop(int sig) { stop_signal = sig; }
static void on_alarm(int sig) { (void)sig; /* only interrupts a syscall */ }

static void setup_signals(void)
{
	struct sigaction sa;
	memset(&sa, 0, sizeof sa);
	sa.sa_handler = on_stop;          /* no SA_RESTART: poll() returns EINTR */
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);
	sa.sa_handler = on_alarm;
	sigaction(SIGALRM, &sa, NULL);
	signal(SIGPIPE, SIG_IGN);
	/* An ssh session closing must NOT end the tablet: ignore SIGHUP. */
	signal(SIGHUP, SIG_IGN);
}

/* One-shot timer that interrupts a blocking syscall with SIGALRM (EINTR). */
static void guard_arm(int ms)
{
	struct itimerval it;
	memset(&it, 0, sizeof it);
	it.it_value.tv_sec = ms / 1000;
	it.it_value.tv_usec = (ms % 1000) * 1000;
	setitimer(ITIMER_REAL, &it, NULL);
}
static void guard_disarm(void) { guard_arm(0); }

/* ======================================================================== */
/* Selftest mode: no USB at all                                             */
/* ======================================================================== */

/* "01 01 ff 7f ff 7f": the report bytes as hex (buf >= 3 * REPORT_MAX) */
static const char *hexrep(char *buf, const uint8_t *r)
{
	int i, n = report_len(r), o = 0;
	buf[0] = 0;
	for (i = 0; i < n; i++)
		o += sprintf(buf + o, i ? " %02x" : "%02x", r[i]);
	return buf;
}

static int selftest(const char *input, int seconds)
{
	struct touch t;
	int64_t end;

	setup_signals();
	logmsg("SELFTEST: reading %s for %d s (no USB, no FunctionFS, no grab)",
	       input, seconds);
	if (touch_open(&t, input) < 0)
		return 1;
	end = now_ms() + (int64_t)seconds * 1000;

	while (!stop_signal && now_ms() < end) {
		struct pollfd p = { .fd = t.fd, .events = POLLIN };
		struct input_event ev[32];
		ssize_t n;
		int i;

		if (poll(&p, 1, 200) <= 0)
			continue;
		n = read(t.fd, ev, sizeof ev);
		if (n < 0) {
			if (errno == EAGAIN || errno == EINTR)
				continue;
			logmsg("read %s: %s", input, strerror(errno));
			break;
		}
		for (i = 0; i < (int)(n / (ssize_t)sizeof ev[0]); i++) {
			if (touch_event(&t, &ev[i])) {
				int hx, hy;
				uint8_t r[REPORT_MAX];
				char hb[3 * REPORT_MAX + 1];
				touch_scaled(&t, &hx, &hy);
				make_report(r, t.down, hx, hy);
				printf("slot0 %-4s raw(%5d,%5d) -> hid(%5d,%5d) report %s\n",
				       t.down ? "DOWN" : "up", t.raw_x, t.raw_y, hx, hy, hexrep(hb, r));
				fflush(stdout);
			}
		}
	}
	close(t.fd);
	logmsg("SELFTEST done");
	return 0;
}

/* --synthetic --selftest: print the generated reports in real time */
static int synth_selftest(int seconds, int click_every)
{
	int64_t t0, end;
	uint8_t last[REPORT_LEN];
	int have_last = 0;

	setup_signals();
	logmsg("SELFTEST synthetic: %d s, click every %d s (no USB, no FunctionFS, no input)",
	       seconds, click_every);
	t0 = now_ms();
	end = t0 + (int64_t)seconds * 1000;
	while (!stop_signal) {
		int64_t now = now_ms(), t = now - t0;
		int down, x, y, side;
		uint8_t r[REPORT_MAX];
		char hb[3 * REPORT_MAX + 1];
		if (now >= end)
			break;
		side = synth_at(t, click_every, &down, &x, &y);
		synth_log(side, down, x, y);
		make_report(r, down, x, y);
		if (!have_last || memcmp(r, last, REPORT_LEN) != 0) {
			printf("t=%6lld ms side %d %-4s hid(%5d,%5d) report %s\n",
			       (long long)t, side, down ? "DOWN" : "up", x, y, hexrep(hb, r));
			fflush(stdout);
			memcpy(last, r, REPORT_LEN);
			have_last = 1;
		}
		poll(NULL, 0, synth_next_step_ms(now_ms() - t0));
	}
	logmsg("SELFTEST synthetic done");
	return 0;
}

/* --selftest --touch-src --tap-click: what the gesture layer outputs */
static struct tap st_tap;
static int st_tap_on, st_abs_btn, st_rbtn;
static int64_t st_t0;

static void st_abs(int btn, int hx, int hy, const char *why)
{
	uint8_t r[REPORT_MAX];
	char hb[3 * REPORT_MAX + 1];
	if (btn == st_abs_btn)
		return;                      /* only button transitions */
	st_abs_btn = btn;
	make_report(r, btn, hx, hy);
	printf("button %-4s hid(%5d,%5d) report %s  t=%lld%s%s\n", btn ? "DOWN" : "up",
	       hx, hy, hexrep(hb, r), (long long)(now_ms() - st_t0),
	       why ? "  <- " : "", why ? why : "");
	fflush(stdout);
}

static void st_rel_btn(int btn, const char *why)
{
	uint8_t r[REPORT_MAX];
	char hb[3 * REPORT_MAX + 1];
	st_rbtn = btn;
	make_rel_report(r, btn, 0, 0);
	printf("mbutton %-4s report %s  t=%lld%s%s\n", btn ? "DOWN" : "up", hexrep(hb, r),
	       (long long)(now_ms() - st_t0), why ? "  <- " : "", why ? why : "");
	fflush(stdout);
}

static void st_rel_move(int dx, int dy)
{
	printf("mmove (%+d,%+d) button %s\n", dx, dy, st_rbtn ? "DOWN" : "up");
	fflush(stdout);
}

/* Pen: every state change ("pen TIP|HOVER|OUT") and every move ("pmove") */
static void st_pen(int flags, int hx, int hy, const char *why)
{
	uint8_t r[REPORT_MAX];
	char hb[3 * REPORT_MAX + 1];
	static int last = -1;
	make_pen_report(r, flags, hx, hy);
	if (flags == last) {
		printf("pmove hid(%5d,%5d) report %s\n", hx, hy, hexrep(hb, r));
	} else {
		printf("pen %-5s hid(%5d,%5d) report %s  t=%lld%s%s\n",
		       (flags & PEN_BARREL) ? ((flags & PEN_TIP) ? "BTIP" : "BAR") :
		       (flags & PEN_TIP) ? "TIP" : flags ? "HOVER" : "OUT", hx, hy, hexrep(hb, r),
		       (long long)(now_ms() - st_t0), why ? "  <- " : "", why ? why : "");
		last = flags;
	}
	fflush(stdout);
}

static const struct tap_out st_out = { st_abs, st_rel_btn, st_rel_move, st_pen };

static void st_set_mode(int m)
{
	printf("mode %s\n", mode_name(m));
	fflush(stdout);
	if (st_tap_on) {
		tap_set_pmode(&st_tap, &st_out, m);
		if (fifo_gain) {
			st_tap.gain = fifo_gain;
			printf("mouse speed %d%%\n", fifo_gain);
			fflush(stdout);
		}
	}
}

/* round 11: Left / Right (barrel) button records */
static void st_cmd(int cmd)
{
	int done = st_tap_on && tap_cmd(&st_tap, &st_out, cmd, now_ms());
	printf("command %s%s\n", cmd == CTL_CLICK ? "click" : "barrel", done ? "" : " (ignored)");
	fflush(stdout);
}

static void fifo_selftest_emit(struct touch *t, const char *why)
{
	int hx, hy;
	uint8_t r[REPORT_MAX];
	char hb[3 * REPORT_MAX + 1];
	touch_scaled(t, &hx, &hy);
	if (st_tap_on) {
		/* finger state only; the button lines come from the tap layer */
		printf("touch %-4s raw(%5d,%5d) -> hid(%5d,%5d)%s%s%s\n",
		       t->down ? "DOWN" : "up", t->raw_x, t->raw_y, hx, hy, t->ink ? " ink" : "",
		       why ? "  <- " : (t->forced ? "  <- resync" : ""), why ? why : "");
		fflush(stdout);
		tap_frame_ink(&st_tap, &st_out, t->down, t->raw_x, t->raw_y, hx, hy, t->ink, now_ms(),
			      why ? why : (t->forced ? "touch state resync" : NULL));
		t->forced = 0;
		return;
	}
	t->forced = 0;
	make_report(r, t->down, hx, hy);
	printf("fifo  %-4s raw(%5d,%5d) -> hid(%5d,%5d) report %s%s%s%s\n",
	       t->down ? "DOWN" : "up", t->raw_x, t->raw_y, hx, hy,
	       hexrep(hb, r), t->ink ? " ink" : "", why ? "  <- " : "", why ? why : "");
	fflush(stdout);
}

/* --selftest --touch-src PATH: create the FIFO, print what arrives, remove it */
static int fifo_selftest(const char *path, int xmax, int ymax, int seconds, int tap, int gain)
{
	struct fifo_src f;
	struct touch t;
	int64_t end;

	memset(&f, 0, sizeof f);
	f.path = path;
	setup_signals();
	logmsg("SELFTEST FIFO: %s for %d s, range X 0..%d Y 0..%d (no USB, no FunctionFS, no grab)%s",
	       path, seconds, xmax, ymax, tap ? ", --tap-click (starts in mousepad mode)" : "");
	st_tap_on = tap;
	st_t0 = now_ms();
	tap_init(&st_tap, MODE_DEFAULT == MODE_MOUSE, gain);
	if (tap)
		fifo_ctl_hook = st_set_mode;
	fifo_cmd_hook = st_cmd;
	if (fifo_start(&f, &t, xmax, ymax) < 0) {
		fifo_remove(&f);
		return 1;
	}
	end = now_ms() + (int64_t)seconds * 1000;
	while (!stop_signal) {
		int64_t now = now_ms();
		struct pollfd p = { .fd = t.fd, .events = POLLIN };
		int timeout = 200, r;
		if (now >= end)
			break;
		if (end - now < timeout)
			timeout = (int)(end - now);
		timeout = fifo_timeout(&f, &t, now, timeout);
		if (tap)
			timeout = tap_timeout(&st_tap, now, timeout);
		if (t.fd >= 0 && now >= f.skip_until) {
			r = poll(&p, 1, timeout);
		} else {
			r = poll(NULL, 0, timeout);
			p.revents = 0;
			if (!f.disabled && t.fd < 0 && now_ms() >= f.skip_until)
				fifo_open(&f, &t, now_ms());   /* retry a failed reopen */
		}
		if (r > 0 && p.revents)
			fifo_service(&f, &t, p.revents, fifo_selftest_emit);
		fifo_timers(&f, &t, now_ms(), fifo_selftest_emit);
		if (tap)
			tap_tick(&st_tap, &st_out, now_ms());
	}
	if (t.fd >= 0)
		close(t.fd);
	fifo_remove(&f);
	if (tap) {
		tap_release(&st_tap, &st_out);
		if (st_tap.pen)
			pen_lift(&st_tap, &st_out, "selftest end");
		logmsg("SELFTEST tap-click: %u clicks (%u of them double-tap clicks), %u drags, %u aborts, %u mode records, %u pen strokes, %u ink presses, %u button clicks, %u command records",
		       st_tap.clicks, st_tap.dclicks, st_tap.drags, st_tap.aborts, f.rx.ctl, st_tap.strokes,
		       st_tap.inks, st_tap.bclicks, f.rx.cmds);
	}
	logmsg("SELFTEST FIFO done (%u resyncs, %u bytes discarded, dropped %u partial records, %u writer hangups, %u failed opens%s)",
	       f.rx.bad, f.rx.discarded, f.rx.dropped, f.hangups, f.open_fails,
	       f.disabled ? ", FIFO given up" : "");
	return 0;
}

/* ======================================================================== */
/* Linux AIO via raw syscalls (glibc has no wrappers; no libaio needed)     */
/* ======================================================================== */

static int sys_io_setup(unsigned nr, aio_context_t *ctx)
{ return (int)syscall(__NR_io_setup, nr, ctx); }
static int sys_io_submit(aio_context_t ctx, long n, struct iocb **p)
{ return (int)syscall(__NR_io_submit, ctx, n, p); }
/*
 * Timeout for the raw io_getevents syscall. NOT "struct timespec": the cross
 * compiler defaults to _TIME_BITS=64, which makes struct timespec 16 bytes on
 * 32-bit ARM, but __NR_io_getevents is the legacy syscall that expects the
 * kernel's old timespec = two native longs (8 bytes on ARM32, 16 on x86_64).
 */
struct kernel_old_ts { long tv_sec; long tv_nsec; };

static int sys_io_getevents(aio_context_t ctx, long min, long max,
			    struct io_event *ev, struct kernel_old_ts *ts)
{ return (int)syscall(__NR_io_getevents, ctx, min, max, ev, ts); }
static int sys_io_cancel(aio_context_t ctx, struct iocb *cb, struct io_event *ev)
{ return (int)syscall(__NR_io_cancel, ctx, cb, ev); }

/* ======================================================================== */
/* Pure decision helpers (unit-tested on the PC by tests/logic_check.c)    */
/* ======================================================================== */

enum ep0_action {
	EP0_CONTINUE,   /* harmless: just keep going                           */
	EP0_BACKOFF,    /* setup still pending in f_fs/mtu3: skip ep0 a while  */
	EP0_FATAL,      /* ep0 is unusable: shut down and restore              */
};

/*
 * What to do when read() on ep0 fails with errno `err` (see the ep0 notes at
 * the top of this file and f_fs.c ffs_ep0_read()):
 *   EAGAIN  no event queued (O_NONBLOCK)                        -> continue
 *   EIDRM   the pending setup was cancelled by a newer event;
 *           f_fs has cleared its state, events follow           -> continue
 *   EINTR   our SIGALRM guard (or a stop signal) interrupted a
 *           read that had queued a status request; the request
 *           stays queued (mtu3 cannot dequeue ep0)               -> backoff
 *   EBUSY   setup pending for an OUT request; f_fs tried to queue
 *           the status request again and mtu3 refused (one is
 *           still queued)                                        -> backoff
 *   EL2HLT  setup pending for an IN request; f_fs "stalled" and
 *           cleared its state (mtu3 refused the halt, harmless)  -> backoff
 *   ESRCH   f_fs could not stall (can_stall 0), still pending    -> backoff
 *   anything else (EBADFD after unbind, ENODEV, EFAULT, ...)     -> fatal
 */
static enum ep0_action ep0_error_action(int err)
{
	switch (err) {
	case EAGAIN:
	case EIDRM:
		return EP0_CONTINUE;
	case EINTR:
	case EBUSY:
	case EL2HLT:
	case ESRCH:
		return EP0_BACKOFF;
	default:
		return EP0_FATAL;
	}
}

/*
 * An ep1 report finished with result `res` (bytes or -errno). Returns 1 if
 * the latest state must be sent again: a cancelled/failed report may have
 * been the final "finger up", and losing it would leave the PC's button
 * stuck down. Only while the function is enabled (after DISABLE there is no
 * host to send to).
 */
static int ep1_needs_resend(long res, int enabled)
{
	return res < 0 && enabled;
}

/*
 * The ep1 coalescing rule: at most ONE report is in flight. While it is,
 * new input only overwrites A.report (and sets pending); when the host has
 * taken the in-flight report, the newest state, and only that, is sent. So
 * producing states faster than the host polls (synthetic 50 ms steps,
 * 80 Hz touch, a FIFO writer) never queues anything.
 */
static int ep1_can_submit(int enabled, int suspended, int inflight, int pending,
			  int64_t now, int64_t resend_after)
{
	return enabled && !suspended && !inflight && pending && now >= resend_after;
}

/*
 * Resubmission holdoff after a failed/cancelled ep1 report. A host that has
 * configured us but does not poll (asleep, no driver) would otherwise get a
 * submit, a 1 s timeout, io_cancel and an mtu3 queue flush about once a
 * second for the whole run (with new input arriving all the time; with no
 * new input the newest report just stays queued, see ep1_should_cancel).
 * *cur is the holdoff state (0 = reset). Returns
 * the wait to use now (50, 100, 200, 400, 800, 1000, 1000, ...) and
 * advances *cur; a completed report resets *cur to 0. Only the latest state
 * is ever resent (A.report), so nothing queues up meanwhile.
 */
static int ep1_holdoff_next(int *cur)
{
	int wait = *cur < EP1_HOLDOFF_MIN_MS ? EP1_HOLDOFF_MIN_MS : *cur;
	*cur = wait >= EP1_HOLDOFF_MAX_MS / 2 ? EP1_HOLDOFF_MAX_MS : wait * 2;
	return wait;
}

/*
 * Should a report that has been in flight since `since` be cancelled now?
 * Only if it is older than AIO_TIMEOUT_MS AND a newer state is waiting
 * (pending). If the in-flight report already IS the newest state, it stays
 * queued: a host that stopped polling (sleep, busy) gets exactly that
 * state, e.g. the final pen-up, the moment it polls again, instead of
 * waiting for a cancel/holdoff/resubmit cycle. (While a report is in
 * flight, pending only goes 0 -> 1; only a submit clears it.) The exit
 * path, DISABLE and unplug still end the request (cancel / -ESHUTDOWN).
 */
static int ep1_should_cancel(int inflight, int cancel_sent, int pending,
			     int64_t now, int64_t since)
{
	return inflight && !cancel_sent && pending && now - since >= AIO_TIMEOUT_MS;
}

/* pending after a bus RESUME: 1 (send the current state once), except when
 * the in-flight report already holds exactly the current state; then keep
 * the old flag (0), so that queued report is not cancelled. A dead request
 * that is still unreaped is resent by ep1_reap() anyway (res < 0). */
static int ep1_resume_pending(int pending, int inflight, int inflight_is_current)
{
	if (inflight && inflight_is_current)
		return pending;
	return 1;
}

/* ======================================================================== */
/* The USB function (normal run)                                            */
/* ======================================================================== */

/*
 * --tap-click: ordered queue of button EDGES (round 8). The coalescing rule
 * above ("latest state only") would let a click's press and release
 * collapse into nothing when the host is slow. So every report that
 * changes a button (and, in Mousepad, the motion summed up before it)
 * goes into this small FIFO, and ep1_try_send() drains it BEFORE the
 * latest-state slot (A.report / pending) and the summed relative motion
 * (A.acc_dx/dy). Positions still coalesce (absolute: newest wins;
 * relative: deltas are summed, never dropped); edges are never coalesced.
 * Bounded: on overflow (EQ_MAX edges waiting, i.e. a host that has not
 * polled for a long time) the queued edges are discarded and the LATEST
 * state of each collection is resent, so the button can never stay stuck.
 * The legacy modes (no --tap-click) never put anything in here.
 */
struct edgeq {
	uint8_t r[EQ_MAX][REPORT_MAX];
	int head, n;
	unsigned overflows;
};

/* append; 0 = overflow: the queue was emptied (caller resends latest) */
static int eq_push(struct edgeq *q, const uint8_t *r)
{
	if (q->n >= EQ_MAX) {
		q->n = 0;
		q->head = 0;
		q->overflows++;
		return 0;
	}
	memcpy(q->r[(q->head + q->n) % EQ_MAX], r, REPORT_MAX);
	q->n++;
	return 1;
}

/* put a failed edge back in front; 0 = overflow as above */
static int eq_push_front(struct edgeq *q, const uint8_t *r)
{
	if (q->n >= EQ_MAX) {
		q->n = 0;
		q->head = 0;
		q->overflows++;
		return 0;
	}
	q->head = (q->head + EQ_MAX - 1) % EQ_MAX;
	memcpy(q->r[q->head], r, REPORT_MAX);
	q->n++;
	return 1;
}

static void eq_pop(struct edgeq *q)
{
	if (q->n) {
		q->head = (q->head + 1) % EQ_MAX;
		q->n--;
	}
}

enum src_kind { SRC_EVENT, SRC_FIFO, SRC_SYNTH };
enum { KIND_NONE, KIND_EDGE, KIND_ABS, KIND_REL, KIND_PEN };

struct app {
	const char *ffs_dir, *input, *power, *restore;
	int ep0, ep1, efd, power_fd;
	enum src_kind src;
	struct touch t;              /* SRC_EVENT and SRC_FIFO                */
	struct fifo_src fifo;        /* SRC_FIFO                              */
	int range_x, range_y;        /* --touch-range                         */
	int syn_click_every;         /* --synthetic-click-every (s)           */
	int syn_seconds;             /* --synthetic-seconds (0 = forever)     */
	int64_t t_start;             /* start of the run (synthetic clock)    */
	const char *gone_name;       /* --exit-if-gone NAME                   */
	int gone_parent;             /* PPid of the root NAME process at start */
	int gone_misses;
	int64_t next_gone_poll;
	unsigned submits;            /* ep1 requests submitted (for tests)    */
	aio_context_t ctx;
	struct iocb cb;              /* the single in-flight ep1 request      */
	uint8_t inflight_buf[REPORT_MAX];
	int inflight;                /* 1 while cb is queued                  */
	int64_t inflight_since;
	int cancel_sent;
	unsigned ep1_errors;         /* for rate-limited logging              */
	int64_t resend_after;        /* no new submit before this (holdoff)   */
	int holdoff_ms;              /* ep1_holdoff_next() state, 0 = reset   */
	uint8_t report[REPORT_MAX];  /* latest ABSOLUTE state (also GET_REPORT) */
	int pending;                 /* report changed, not yet sent          */
	/* round 8 (--tap-click only; the legacy modes never use these) */
	int tap_click;               /* --tap-click                           */
	int mouse_gain;              /* --mouse-gain                          */
	int mode;                    /* MODE_TABLET / MODE_MOUSE / MODE_PEN   */
	struct tap tap;              /* the gesture state machine             */
	struct edgeq eq;             /* button edges, sent in order first     */
	int rel_btn;                 /* relative mouse: current button        */
	int64_t acc_dx, acc_dy;      /* relative motion not yet sent (summed) */
	int rel_force;               /* send a relative report even if 0,0    */
	int host_btn[4];             /* per report ID: report_state() the host
				      * has confirmed (last completed report);
				      * for the pen: tip + in-range bits      */
	uint8_t pen_report[REPORT_MAX]; /* latest PEN state (also GET_REPORT 3) */
	int pen_pending;             /* pen position changed, not yet sent    */
	uint8_t inflight_kind;       /* where the in-flight report came from  */
	int enabled;                 /* between ENABLE and DISABLE            */
	int suspended;               /* between SUSPEND and RESUME            */
	int was_configured;          /* we saw ENABLE at least once           */
	int64_t next_udc_poll;
	int64_t ep0_backoff_until;   /* ep0 left out of poll() until then     */
	unsigned ep0_soft_errors;    /* for rate-limited logging              */
	uint8_t idle_rate, protocol;
};

static struct app A;

/* Write a pidfile so restore.sh can find us. */
static void write_pidfile(void)
{
	char buf[32];
	int fd = open(PID_PATH, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
	int n = snprintf(buf, sizeof buf, "%d\n", (int)getpid());
	if (fd >= 0) {
		if (write(fd, buf, (size_t)n) < 0) { /* ignore */ }
		close(fd);
	}
}

/* Read /sys/class/udc/<first>/state into buf. Returns 0 on success. */
static int read_udc_state(char *buf, size_t len)
{
	DIR *d = opendir("/sys/class/udc");
	struct dirent *de;
	int ret = -1;
	if (!d)
		return -1;
	while ((de = readdir(d)) != NULL) {
		char path[300];
		int fd;
		ssize_t n;
		if (de->d_name[0] == '.')
			continue;
		snprintf(path, sizeof path, "/sys/class/udc/%s/state", de->d_name);
		fd = open(path, O_RDONLY | O_CLOEXEC);
		if (fd < 0)
			continue;
		n = read(fd, buf, len - 1);
		close(fd);
		if (n > 0) {
			buf[n] = 0;
			while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == ' '))
				buf[--n] = 0;
			ret = 0;
			break;
		}
	}
	closedir(d);
	return ret;
}

/*
 * Returns the pid of a LIVE restore that owns RESTORE_LOCK, or 0 if the lock
 * is stale. "Live" = the pid is alive and its /proc/<pid>/cmdline contains
 * the basename of our restore script (e.g. "restore.sh"), so a recycled pid
 * number does not count. restore.sh writes its pid right after mkdir; if the
 * pid file is still empty we wait 1 s and read it again.
 */
static int restore_lock_owner(void)
{
	char buf[32], path[300], cmd[512];
	const char *base = strrchr(A.restore, '/');
	ssize_t n;
	int pid = 0, tries, i;

	base = base ? base + 1 : A.restore;
	snprintf(path, sizeof path, "%s/pid", RESTORE_LOCK);
	for (tries = 0; tries < 2; tries++) {
		n = read_small(path, buf, sizeof buf);
		if (n > 0 && (pid = atoi(buf)) > 0)
			break;
		if (tries == 0)
			sleep(1);
	}
	if (pid <= 0 || kill(pid, 0) != 0)
		return 0;
	snprintf(path, sizeof path, "/proc/%d/cmdline", pid);
	n = read_small(path, cmd, sizeof cmd);
	if (n <= 0)
		return 0;
	for (i = 0; i < n; i++)          /* arguments are NUL separated */
		if (cmd[i] == 0)
			cmd[i] = ' ';
	return strstr(cmd, base) ? pid : 0;
}

/*
 * The single way out of a normal run. Stops sending, closes every FunctionFS
 * file (the last close makes the kernel unbind the gadget), then starts the
 * restore script in its own session and exits. Never returns.
 */
__attribute__((noreturn))
static void shutdown_and_restore(const char *reason, int exit_code)
{
	struct stat st;
	pid_t pid;

	/* From here on, ignore further stop signals (restore.sh may SIGTERM us
	 * while we are already on the way out). */
	signal(SIGTERM, SIG_IGN);
	signal(SIGINT, SIG_IGN);
	signal(SIGHUP, SIG_IGN);
	logmsg("shutting down: %s", reason);

	/* Cancel an in-flight ep1 report and give it up to 500 ms to finish, so
	 * the kernel request is gone before we close ep1 (a request still
	 * queued would keep ep1 open inside the kernel and delay the unbind to
	 * exit_aio, see the CAVEAT at the top). We do NOT call io_destroy() (it
	 * waits for every request); process exit tears the context down. */
	if (A.inflight) {
		struct io_event ev;
		int64_t until = now_ms() + 500;
		sys_io_cancel(A.ctx, &A.cb, &ev);
		while (now_ms() < until) {
			struct kernel_old_ts zero = { 0, 0 };
			struct io_event evs[4];
			struct pollfd p = { .fd = A.efd, .events = POLLIN };
			poll(&p, 1, 50);
			if (sys_io_getevents(A.ctx, 0, 4, evs, &zero) > 0) {
				A.inflight = 0;
				break;
			}
		}
		if (A.inflight)
			logmsg("warning: ep1 request did not complete after cancel; "
			       "the kernel unbinds only when it does or at exit_aio");
	}

	if (A.ep1 >= 0) { close(A.ep1); A.ep1 = -1; }
	if (A.ep0 >= 0) { close(A.ep0); A.ep0 = -1; }   /* last close -> unbind */
	if (A.t.fd >= 0) { close(A.t.fd); A.t.fd = -1; }
	if (A.power_fd >= 0) { close(A.power_fd); A.power_fd = -1; }
	if (A.efd >= 0) { close(A.efd); A.efd = -1; }
	fifo_remove(&A.fifo);            /* only if we created it */
	unlink(PID_PATH);
	logmsg("FunctionFS files closed");

	/* Skip only if the lock is held by a LIVE restore (a stale lock dir,
	 * e.g. left by a restore killed with SIGKILL, or one whose pid number
	 * was reused by another program, must not disable restore). */
	if (stat(RESTORE_LOCK, &st) == 0) {
		int other = restore_lock_owner();
		if (other > 0) {
			logmsg("restore already running (pid %d holds %s); not starting another",
			       other, RESTORE_LOCK);
			_exit(exit_code);
		}
		logmsg("stale restore lock (no live restore owns it); starting restore anyway");
	}

	pid = fork();
	if (pid == 0) {
		/* child: new session so it survives our exit, then become sh.
		 * Undo our own signal settings first: dispositions set to SIG_IGN
		 * survive exec, and a shell cannot trap a signal that was ignored
		 * when it started, so restore.sh's INT/TERM trap would never run.
		 * SIGHUP stays ignored on purpose (ssh disconnect). */
		signal(SIGTERM, SIG_DFL);
		signal(SIGINT, SIG_DFL);
		signal(SIGPIPE, SIG_DFL);
		signal(SIGALRM, SIG_DFL);
		setsid();
		execl("/bin/sh", "sh", A.restore, "kusbtab", (char *)NULL);
		_exit(127);
	}
	if (pid < 0)
		logmsg("fork for restore failed: %s (run %s by hand!)", strerror(errno), A.restore);
	else
		logmsg("started restore: /bin/sh %s (pid %d)", A.restore, (int)pid);
	_exit(exit_code);
}

/* ---------------- ep1: send reports with AIO ---------------- */

/* anything to send? (edges, the absolute slot, relative motion) */
static int ep1_has_work(void)
{
	return A.eq.n > 0 || A.pending || A.pen_pending || A.rel_force || A.acc_dx || A.acc_dy;
}

/* resend the current state of the active mode's collection (ENABLE,
 * RESUME): never an absolute report in Mousepad or Pen (it would move the
 * pointer to the last absolute position) */
static void ep1_resend_current(void)
{
	if (A.mode == MODE_MOUSE)
		A.rel_force = 1;
	else if (A.mode == MODE_PEN)
		A.pen_pending = 1;
	else
		A.pending = 1;
}

/* the edge queue was emptied (overflow): bring the host's pen to the latest
 * state without skipping "tip up in range" before "out of range" */
static void ep1_pen_overflow(void)
{
	int host = A.host_btn[REPORT_ID_PEN];
	if (A.mode != MODE_PEN && report_state(A.pen_report) == host)
		return;
	if ((host & PEN_TIP) && !(A.pen_report[1] & PEN_TIP)) {
		uint8_t r[REPORT_MAX];
		const uint8_t *c = A.pen_report;
		make_pen_report(r, PEN_INRANGE, c[2] | c[3] << 8, c[4] | c[5] << 8);
		if (report_state(r) != report_state(c))
			eq_push(&A.eq, r);           /* the queue is empty here */
	}
	A.pen_pending = 1;
}

/* the edge queue overflowed and was emptied: resend the latest state of
 * every collection whose button the host may have wrong, and of the active
 * one, so no button can stay stuck */
static void ep1_overflow(void)
{
	if (log_this(A.eq.overflows))
		logmsg("ep1: %d button edges waiting (host not polling): dropped them, resending the latest state (overflow %u)",
		       EQ_MAX, A.eq.overflows);
	if (A.mode == MODE_TABLET || report_btn(A.report) != A.host_btn[REPORT_ID_ABS])
		A.pending = 1;
	if (A.mode == MODE_MOUSE || A.rel_btn != A.host_btn[REPORT_ID_REL])
		A.rel_force = 1;
	ep1_pen_overflow();
}

/* pick the next report: queued edges first, then the absolute slot, then
 * the summed relative motion (clamped; the rest stays summed) */
static int ep1_next(uint8_t *out, int *dx, int *dy)
{
	*dx = *dy = 0;
	if (A.eq.n) {
		memcpy(out, A.eq.r[A.eq.head], REPORT_MAX);
		return KIND_EDGE;
	}
	if (A.pending) {
		memset(out, 0, REPORT_MAX);
		memcpy(out, A.report, REPORT_LEN);   /* newest state only */
		return KIND_ABS;
	}
	if (A.pen_pending) {
		memcpy(out, A.pen_report, REPORT_MAX); /* newest pen state only */
		return KIND_PEN;
	}
	if (A.rel_force || A.acc_dx || A.acc_dy) {
		*dx = rel_clamp(A.acc_dx);
		*dy = rel_clamp(A.acc_dy);
		make_rel_report(out, A.rel_btn, *dx, *dy);
		return KIND_REL;
	}
	return KIND_NONE;
}

/* the chosen report left (submitted, or dropped after a hard error) */
static void ep1_consume(int kind, int dx, int dy)
{
	switch (kind) {
	case KIND_EDGE: eq_pop(&A.eq); break;
	case KIND_ABS:  A.pending = 0; break;
	case KIND_PEN:  A.pen_pending = 0; break;
	case KIND_REL:  A.acc_dx -= dx; A.acc_dy -= dy; A.rel_force = 0; break;
	}
}

static void ep1_try_send(void)
{
	struct iocb *p = &A.cb;
	int kind, dx, dy;
	/* coalescing rule + short pause after a failed report (resend_after) */
	if (!ep1_can_submit(A.enabled, A.suspended, A.inflight, ep1_has_work(),
			    now_ms(), A.resend_after))
		return;
	kind = ep1_next(A.inflight_buf, &dx, &dy);
	if (kind == KIND_NONE)
		return;
	memset(&A.cb, 0, sizeof A.cb);
	A.cb.aio_fildes = (uint32_t)A.ep1;
	A.cb.aio_lio_opcode = IOCB_CMD_PWRITE;
	A.cb.aio_buf = (uint64_t)(uintptr_t)A.inflight_buf;
	A.cb.aio_nbytes = (uint64_t)report_len(A.inflight_buf);
	A.cb.aio_flags = IOCB_FLAG_RESFD;   /* signal completion on A.efd */
	A.cb.aio_resfd = (uint32_t)A.efd;
	if (sys_io_submit(A.ctx, 1, &p) == 1) {
		A.inflight = 1;
		A.inflight_since = now_ms();
		A.cancel_sent = 0;
		A.inflight_kind = (uint8_t)kind;
		ep1_consume(kind, dx, dy);
		A.submits++;
	} else if (errno != EAGAIN) {
		logmsg("io_submit ep1: %s (report dropped)", strerror(errno));
		ep1_consume(kind, dx, dy);
		if (kind == KIND_EDGE)           /* never lose the final state */
			ep1_resend_current();
	} else {
		/* ep1 disabled in the kernel before we read DISABLE: back off
		 * instead of retrying every loop */
		A.resend_after = now_ms() + ep1_holdoff_next(&A.holdoff_ms);
	}
}

/* The in-flight report (A.inflight_buf) finished with result res. */
static void ep1_finished(long res)
{
	const uint8_t *r = A.inflight_buf;
	int id = report_id(r);
	A.inflight = 0;
	if (res >= 0) {
		A.holdoff_ms = 0;            /* the host takes reports again */
		A.host_btn[id] = report_state(r);
	}
	if (res < 0 && res != -ESHUTDOWN && res != -ECONNRESET &&
	    log_this(++A.ep1_errors))
		logmsg("ep1 report finished with error %ld", res);
	/* The report may have been cancelled (host not polling) or
	 * failed. It might be the final "finger up": send the latest
	 * state again, otherwise the PC's button could stay pressed. */
	if (ep1_needs_resend(res, A.enabled)) {
		int requeued = 0;
		if (A.tap_click && report_state(r) != A.host_btn[id]) {
			/* a button edge the host never got: it goes out again
			 * BEFORE anything newer (order of press/release kept) */
			if (!eq_push_front(&A.eq, r))
				ep1_overflow();
			requeued = 1;
		} else if (id == REPORT_ID_REL) {
			/* motion only: add it back to the sum (never lost) */
			A.acc_dx += rel_dx(r);
			A.acc_dy += rel_dy(r);
		}
		if (id == REPORT_ID_ABS && (!A.tap_click || A.mode == MODE_TABLET))
			A.pending = 1;
		/* a cancelled pen move: the latest pen state goes out again (a
		 * requeued pen edge already brings the host up to date in order;
		 * the queue behind it holds every later edge) */
		if (id == REPORT_ID_PEN && A.mode == MODE_PEN && !requeued)
			A.pen_pending = 1;
		/* Wait before resubmitting, 50 ms doubling up to 1 s
		 * (ep1_holdoff_next): a host that does not poll, while
		 * new input keeps coming, then costs a cancel + mtu3
		 * flush at most every ~2 s; and after the kernel has disabled ep1
		 * but before we read DISABLE on ep0, f_fs fails every
		 * submit at once with -EAGAIN (ffs_epfile_io, !ep &&
		 * O_NONBLOCK), where an immediate resend would spin. */
		A.resend_after = now_ms() + ep1_holdoff_next(&A.holdoff_ms);
	}
}

/* eventfd readable: one or more ep1 requests finished */
static void ep1_reap(void)
{
	uint64_t cnt;
	struct io_event evs[4];
	struct kernel_old_ts zero = { 0, 0 };
	int n, i;
	if (read(A.efd, &cnt, sizeof cnt) < 0) { /* EAGAIN is fine */ }
	n = sys_io_getevents(A.ctx, 0, 4, evs, &zero);
	for (i = 0; i < n; i++)
		ep1_finished((long)evs[i].res);
}

/* called every loop: a report the host has not taken in AIO_TIMEOUT_MS is
 * cancelled only when a newer state waits behind it (ep1_should_cancel);
 * the newest state itself stays queued until the host polls */
static void ep1_check_timeout(void)
{
	struct io_event ev;
	if (!A.inflight || now_ms() - A.inflight_since < AIO_TIMEOUT_MS)
		return;
	if (!A.cancel_sent && !ep1_has_work())
		return;                  /* newest state: leave it queued */
	if (ep1_should_cancel(A.inflight, A.cancel_sent, ep1_has_work(),
			      now_ms(), A.inflight_since)) {
		int r = sys_io_cancel(A.ctx, &A.cb, &ev);
		A.cancel_sent = 1;
		if (log_this(++A.ep1_errors))
			logmsg("ep1 report not taken by host in %d ms, cancel -> %d (%s)",
			       AIO_TIMEOUT_MS, r, r < 0 ? strerror(errno) : "ok");
		/* In 4.9 a successful cancel returns -EINPROGRESS and the
		 * completion still arrives on the eventfd. */
	} else if (now_ms() - A.inflight_since > 5 * AIO_TIMEOUT_MS) {
		static int warned;
		if (!warned++)
			logmsg("warning: cancelled ep1 report still not completed; no new reports until it does");
	}
}

/* ---------------- ep0: control requests and events ---------------- */

/* After an interrupted ep0 transfer the request stays queued in mtu3 and f_fs
 * keeps the setup pending; leave ep0 out of poll() for a while (it would
 * report POLLIN all the time). Any later host event clears the state. */
static void ep0_start_backoff(const char *what, int err)
{
	A.ep0_backoff_until = now_ms() + EP0_BACKOFF_MS;
	if (log_this(++A.ep0_soft_errors))
		logmsg("ep0 %s: %s (not fatal; setup stays pending until the next host event)",
		       what, strerror(err));
}

/* Data stage IN (device -> host). The kernel waits for the host here, so we
 * arm a SIGALRM guard: if the host never reads, write() returns EINTR. */
static void ep0_reply(const void *data, size_t len)
{
	ssize_t r;
	guard_arm(EP0_GUARD_MS);
	r = write(A.ep0, data, len);
	guard_disarm();
	if (r < 0) {
		int e = errno;
		if (ep0_error_action(e) == EP0_BACKOFF)
			ep0_start_backoff("reply", e);
		else
			logmsg("ep0 reply failed: %s", strerror(e));
	}
}

/*
 * "Status stage" for an OUT request without data (SET_IDLE etc.). mtu3 has
 * already ACKed it on the bus; this read() only tells f_fs we are done. The
 * kernel trims the length to wLength (0) and queues a zero-length request,
 * which mtu3 completes when the next SETUP packet arrives (often within the
 * guard time: Windows sends GET_DESCRIPTOR(Report) right after SET_IDLE).
 * If not, the guard interrupts us; that is expected and not an error.
 */
static void ep0_ack(void)
{
	uint8_t buf[8];
	ssize_t r;
	guard_arm(EP0_GUARD_MS);
	r = read(A.ep0, buf, sizeof buf);
	guard_disarm();
	if (r < 0) {
		int e = errno;
		if (ep0_error_action(e) == EP0_BACKOFF)
			ep0_start_backoff("ack", e);
		else if (e != EIDRM)
			logmsg("ep0 ack failed: %s", strerror(e));
	}
}

/* Stall: for an IN request read(), for an OUT request write() (f_fs.c). */
static void ep0_stall(int dir_in)
{
	uint8_t dummy = 0;   /* 1 byte; f_fs stalls before looking at the length */
	ssize_t r = dir_in ? read(A.ep0, &dummy, 1) : write(A.ep0, &dummy, 1);
	if (r < 0 && errno != EL2HLT)
		logmsg("ep0 stall: %s", strerror(errno));
}

static void handle_setup(const struct usb_ctrlrequest *s)
{
	unsigned type = s->bRequestType, req = s->bRequest;
	unsigned value = s->wValue, index = s->wIndex, len = s->wLength;
	int dir_in = (type & USB_DIR_IN) != 0;
	uint8_t one;

	/* wValue etc. are little endian on the wire; ARM and x86 are both LE. */
	logmsg("SETUP type=%02x req=%02x value=%04x index=%04x len=%u",
	       type, req, value, index, len);

	/* Note: GET_STATUS and CLEAR/SET_FEATURE(ENDPOINT_HALT) never get here;
	 * the mtu3 UDC driver answers them itself (mtu3_gadget_ep0.c,
	 * ep0_get_status / ep0_handle_feature). */

	/* Standard GET_DESCRIPTOR to the interface: HID report/HID descriptor */
	if (type == 0x81 && req == USB_REQ_GET_DESCRIPTOR) {
		if ((value >> 8) == 0x22) {            /* Report descriptor */
			ep0_reply(hid_report_desc, sizeof hid_report_desc < len ?
				  sizeof hid_report_desc : len);
			return;
		}
		if ((value >> 8) == 0x21) {            /* HID descriptor    */
			uint8_t d[128];
			build_descriptors(d);
			/* HID descriptor is at offset 20 (header) + 9 (interface) */
			ep0_reply(d + 29, len < 9 ? len : 9);
			return;
		}
		ep0_stall(dir_in);
		return;
	}

	/* HID class requests, interface recipient */
	if (type == 0xA1) {                    /* class, IN, interface */
		switch (req) {
		case 0x01:                     /* GET_REPORT */
			if ((value >> 8) == 1) {  /* input report; low byte = ID */
				if ((value & 0xFF) == REPORT_ID_REL) {
					uint8_t rr[REPORT_MAX];
					make_rel_report(rr, A.rel_btn, 0, 0);
					ep0_reply(rr, REL_REPORT_LEN < len ? REL_REPORT_LEN : len);
				} else if ((value & 0xFF) == REPORT_ID_PEN) {
					ep0_reply(A.pen_report, PEN_REPORT_LEN < len ? PEN_REPORT_LEN : len);
				} else {
					ep0_reply(A.report, REPORT_LEN < len ? REPORT_LEN : len);
				}
				return;
			}
			break;
		case 0x02:                     /* GET_IDLE */
			one = A.idle_rate;
			ep0_reply(&one, len < 1 ? len : 1);
			return;
		case 0x03:                     /* GET_PROTOCOL */
			one = A.protocol;
			ep0_reply(&one, len < 1 ? len : 1);
			return;
		}
	} else if (type == 0x21 && len == 0) { /* class, OUT, interface, no data */
		switch (req) {
		case 0x0A:                     /* SET_IDLE */
			A.idle_rate = (uint8_t)(value >> 8);
			ep0_ack();
			return;
		case 0x0B:                     /* SET_PROTOCOL (we only do report) */
			A.protocol = (uint8_t)(value & 0xFF);
			ep0_ack();
			return;
		}
	}
	/* Any other OUT request without a data stage: mtu3 has ALREADY ACKed
	 * its status stage (mtu3_gadget_ep0.c ep0_handle_setup "finish"), so a
	 * stall now would only hit the NEXT control transfer. Just ACK it. */
	if (!dir_in && len == 0) {
		ep0_ack();
		return;
	}
	/* Everything else (SET_REPORT with data, unknown IN, vendor...) -> stall */
	ep0_stall(dir_in);
}

static const char *ev_name(int t)
{
	switch (t) {
	case FUNCTIONFS_BIND: return "BIND";
	case FUNCTIONFS_UNBIND: return "UNBIND";
	case FUNCTIONFS_ENABLE: return "ENABLE";
	case FUNCTIONFS_DISABLE: return "DISABLE";
	case FUNCTIONFS_SETUP: return "SETUP";
	case FUNCTIONFS_SUSPEND: return "SUSPEND";
	case FUNCTIONFS_RESUME: return "RESUME";
	}
	return "?";
}

static void handle_ep0(void)
{
	struct usb_functionfs_event ev[4];
	ssize_t n;
	int i;

	/* Normally this read never blocks (O_NONBLOCK). But while f_fs has a
	 * setup pending for an OUT request and mtu3 has no request queued,
	 * f_fs queues a status request and WAITS for it (ignoring O_NONBLOCK);
	 * the guard bounds that wait. */
	guard_arm(EP0_READ_GUARD_MS);
	n = read(A.ep0, ev, sizeof ev);
	guard_disarm();
	if (n < 0) {
		int e = errno;
		switch (ep0_error_action(e)) {
		case EP0_CONTINUE:   /* nothing queued / setup cancelled */
			return;
		case EP0_BACKOFF:
			ep0_start_backoff("read", e);
			return;
		case EP0_FATAL:
			break;
		}
		logmsg("ep0 read: %s", strerror(e));
		shutdown_and_restore("ep0 read error", 1);
	}
	for (i = 0; i < (int)(n / (ssize_t)sizeof ev[0]); i++) {
		if (ev[i].type != FUNCTIONFS_SETUP)
			logmsg("event %s", ev_name(ev[i].type));
		switch (ev[i].type) {
		case FUNCTIONFS_BIND:
			break;
		case FUNCTIONFS_ENABLE:          /* host selected our configuration */
			A.enabled = 1;
			A.suspended = 0;
			A.was_configured = 1;
			/* fresh host: no button is down there; edges queued
			 * before it existed are stale. Send current state once. */
			A.eq.n = 0;
			A.eq.head = 0;
			A.host_btn[REPORT_ID_ABS] = A.host_btn[REPORT_ID_REL] = 0;
			A.host_btn[REPORT_ID_PEN] = 0;
			if (A.tap_click)
				ep1_resend_current();
			else
				A.pending = 1;
			A.holdoff_ms = 0;            /* fresh host: no holdoff */
			A.resend_after = 0;
			break;
		case FUNCTIONFS_DISABLE:         /* unplug, reset or deconfigure */
			A.enabled = 0;
			shutdown_and_restore("DISABLE (cable unplugged or host deconfigured)", 0);
			break;
		case FUNCTIONFS_UNBIND:          /* gadget removed from UDC */
			A.enabled = 0;
			shutdown_and_restore("UNBIND (gadget removed)", 0);
			break;
		case FUNCTIONFS_SUSPEND:         /* host suspended the bus */
			A.suspended = 1;
			break;
		case FUNCTIONFS_RESUME:
			A.suspended = 0;
			/* resend the current state, unless exactly that state is
			 * still queued on ep1 (suspend does not dequeue it): then
			 * the host takes it on its first poll, and a pending flag
			 * would only make ep1_should_cancel() cancel it */
			if (A.tap_click && A.mode == MODE_MOUSE) {
				if (!A.inflight)    /* a zero-motion report */
					A.rel_force = 1;
			} else if (A.tap_click && A.mode == MODE_PEN) {
				A.pen_pending = ep1_resume_pending(A.pen_pending, A.inflight,
					A.inflight && memcmp(A.inflight_buf, A.pen_report, PEN_REPORT_LEN) == 0);
			} else {
				A.pending = ep1_resume_pending(A.pending, A.inflight,
					A.inflight && memcmp(A.inflight_buf, A.report, REPORT_LEN) == 0);
			}
			A.holdoff_ms = 0;            /* host is back: send at once */
			A.resend_after = 0;
			break;
		case FUNCTIONFS_SETUP:
			handle_setup(&ev[i].u.setup);
			break;
		}
	}
}

/* write a whole blob to ep0 (retry if the ffs mutex was busy) */
static int ep0_write_blob(const uint8_t *b, size_t len, const char *what)
{
	int tries;
	for (tries = 0; tries < 50; tries++) {
		ssize_t r = write(A.ep0, b, len);
		if (r == (ssize_t)len) {
			logmsg("wrote %s (%zu bytes)", what, len);
			return 0;
		}
		if (r < 0 && (errno == EAGAIN || errno == EINTR)) {
			usleep(20000);
			continue;
		}
		logmsg("writing %s to ep0 failed: %s", what,
		       r < 0 ? strerror(errno) : "short write");
		return -1;
	}
	logmsg("writing %s: ep0 stayed busy", what);
	return -1;
}

/* new state of the latest report (all sources); coalesced: only the newest
 * state is sent when ep1 is idle (ep1_can_submit) */
static void set_report(int down, int hx, int hy)
{
	uint8_t r[REPORT_LEN];
	make_report(r, down, hx, hy);
	if (memcmp(r, A.report, REPORT_LEN) != 0) {
		memcpy(A.report, r, REPORT_LEN);
		A.pending = 1;
	}
}

/* --tap-click output, Tablet: button edges go to the ordered queue,
 * positions to the latest-state slot */
static unsigned tap_logs;
static void run_abs(int btn, int hx, int hy, const char *why)
{
	uint8_t r[REPORT_MAX];
	make_report(r, btn, hx, hy);
	if (why && log_this(++tap_logs))
		logmsg("tablet: %s at hid(%d,%d)", why, hx, hy);
	if (report_btn(r) != report_btn(A.report)) {
		memcpy(A.report, r, REPORT_LEN);
		if (eq_push(&A.eq, r))
			A.pending = 0;           /* the edge carries the newest state */
		else
			ep1_overflow();
	} else if (memcmp(r, A.report, REPORT_LEN) != 0) {
		memcpy(A.report, r, REPORT_LEN);
		A.pending = 1;
	}
}

/* --tap-click output, Mousepad: motion summed before an edge goes first */
static void run_rel_btn(int btn, const char *why)
{
	uint8_t r[REPORT_MAX];
	if (why && log_this(++tap_logs))
		logmsg("mousepad: %s", why);
	while (A.acc_dx || A.acc_dy) {
		int dx = rel_clamp(A.acc_dx), dy = rel_clamp(A.acc_dy);
		make_rel_report(r, A.rel_btn, dx, dy);
		A.acc_dx -= dx;
		A.acc_dy -= dy;
		if (!eq_push(&A.eq, r)) {
			A.acc_dx = A.acc_dy = 0;
			ep1_overflow();
			break;
		}
	}
	A.rel_btn = btn;
	make_rel_report(r, btn, 0, 0);
	if (eq_push(&A.eq, r))
		A.rel_force = 0;
	else
		ep1_overflow();
}

static void run_rel_move(int dx, int dy)
{
	/* summed, never dropped (bounded far beyond any real stroke) */
	if (A.acc_dx + dx < 1000000 && A.acc_dx + dx > -1000000) A.acc_dx += dx;
	if (A.acc_dy + dy < 1000000 && A.acc_dy + dy > -1000000) A.acc_dy += dy;
}

/* --tap-click output, Pen (round 10): a change of tip/in-range goes to the
 * ordered queue, preceded by a not yet sent position (so the tip comes up
 * where the host last saw it down); positions go to the latest-state slot */
static void run_pen(int flags, int hx, int hy, const char *why)
{
	static unsigned pen_logs;
	uint8_t r[REPORT_MAX];
	make_pen_report(r, flags, hx, hy);
	/* "in range"/"out of range" are not logged; tip down and lift are
	 * rate limited (log_this); aborts (watchdog, writer gone, ...) always */
	if (why && strcmp(why, "in range") && strcmp(why, "out of range")) {
		int normal = !strcmp(why, "tip down") || !strcmp(why, "lift: tip up");
		if (!normal || log_this(++pen_logs))
			logmsg("pen: %s at hid(%d,%d)", why, hx, hy);
	}
	if (report_state(r) != report_state(A.pen_report)) {
		if (A.pen_pending && !eq_push(&A.eq, A.pen_report))
			ep1_overflow();
		A.pen_pending = 0;
		memcpy(A.pen_report, r, REPORT_MAX);
		if (!eq_push(&A.eq, r))
			ep1_overflow();
	} else if (memcmp(r, A.pen_report, PEN_REPORT_LEN) != 0) {
		memcpy(A.pen_report, r, REPORT_MAX);
		A.pen_pending = 1;
	}
}

static const struct tap_out run_out = { run_abs, run_rel_btn, run_rel_move, run_pen };

/* FIFO mode control record (and MODE_DEFAULT when a writer goes away) */
static void run_set_mode(int m)
{
	if (!A.tap_click)
		return;
	if (m != A.mode)
		logmsg("mode: %s -> %s (%s)", mode_name(A.mode), mode_name(m),
		       m == MODE_MOUSE ? "relative, report ID 2" :
		       m == MODE_PEN ? "pen digitizer, report ID 3" : "absolute, report ID 1");
	tap_set_pmode(&A.tap, &run_out, m);
	A.mode = m;
	if (A.tap.gain != (fifo_gain ? fifo_gain : A.mouse_gain)) {
		A.tap.gain = fifo_gain ? fifo_gain : A.mouse_gain;
		logmsg("mouse speed: %d%%", A.tap.gain);
	}
}

/* round 11: Left / Right (barrel) button records (only with --tap-click) */
static void run_cmd(int cmd)
{
	static unsigned cmd_logs;
	int done;
	if (!A.tap_click)
		return;
	done = tap_cmd(&A.tap, &run_out, cmd, now_ms());
	if (log_this(++cmd_logs))
		logmsg("%s button%s", cmd == CTL_CLICK ? "Left" : "Right (barrel)",
		       done ? "" : " ignored (a button or the tip is down, or not this mode)");
}

/* a frame from event1 or the FIFO changed slot 0 (why: forced pen-up etc.) */
static void touch_emit(struct touch *t, const char *why)
{
	static int last_down = -1;
	int hx, hy;
	touch_scaled(t, &hx, &hy);
	if (A.tap_click)
		tap_frame_ink(&A.tap, &run_out, t->down, t->raw_x, t->raw_y, hx, hy, t->ink, now_ms(),
			      why ? why : (t->forced ? "touch state resync" : NULL));
	else
		set_report(t->down, hx, hy);
	t->forced = 0;
	if (t->down != last_down || why) {   /* log only down/up */
		logmsg("touch %s at hid(%d,%d)%s%s", t->down ? "down" : "up", hx, hy,
		       why ? ": " : "", why ? why : "");
		last_down = t->down;
	}
}

static void handle_touch(void)
{
	struct input_event ev[32];
	ssize_t n = read(A.t.fd, ev, sizeof ev);
	int i;
	if (n < 0) {
		if (errno == EAGAIN || errno == EINTR)
			return;
		logmsg("touch read: %s", strerror(errno));
		shutdown_and_restore("touch device read error", 1);
	}
	for (i = 0; i < (int)(n / (ssize_t)sizeof ev[0]); i++)
		if (touch_event(&A.t, &ev[i]))
			touch_emit(&A.t, NULL);
}

/* synthetic source: one step of the generator */
static void synth_tick(int64_t now)
{
	int down, x, y, side;
	side = synth_at(now - A.t_start, A.syn_click_every, &down, &x, &y);
	synth_log(side, down, x, y);
	set_report(down, x, y);
}

/* The power button is only a secondary exit: on a persistent error just stop
 * watching it (otherwise poll() would report the error forever and spin). */
static void power_drop(const char *why)
{
	logmsg("power device %s: %s; power-button exit disabled", A.power, why);
	close(A.power_fd);
	A.power_fd = -1;
}

static void handle_power(void)
{
	struct input_event ev[16];
	ssize_t n = read(A.power_fd, ev, sizeof ev);
	int i;
	if (n < 0) {
		if (errno != EAGAIN && errno != EINTR)
			power_drop(strerror(errno));
		return;
	}
	if (n == 0) {
		power_drop("end of file");
		return;
	}
	for (i = 0; i < (int)(n / (ssize_t)sizeof ev[0]); i++)
		if (ev[i].type == EV_KEY && ev[i].code == KEY_POWER && ev[i].value == 1)
			shutdown_and_restore("power button pressed", 0);
}

static int run(void)
{
	char path[256];
	uint8_t blob[128];
	size_t len;

	A.ep0 = A.ep1 = A.efd = A.power_fd = -1;
	A.t.fd = -1;
	A.protocol = 1;                  /* report protocol */
	make_pen_report(A.pen_report, 0, 0, 0);   /* pen out of range */
	A.t_start = now_ms();
	setup_signals();
	write_pidfile();
	logmsg("start: pid %d ffs=%s source=%s power=%s restore=%s exit-if-gone=%s",
	       (int)getpid(), A.ffs_dir,
	       A.src == SRC_SYNTH ? "synthetic" : A.src == SRC_FIFO ? A.fifo.path : A.input,
	       A.power ? A.power : "(none)", A.restore, A.gone_name ? A.gone_name : "(off)");
	if (A.src == SRC_SYNTH)
		logmsg("synthetic: square 25%%..75%%, %d ms per side, %d ms steps, click every %d s, stop after %d s (0 = never)",
		       SYN_SIDE_MS, SYN_STEP_MS, A.syn_click_every, A.syn_seconds);

	/* --exit-if-gone: KOReader must be running before we take anything */
	if (A.gone_name) {
		int r = gone_start_scan(A.gone_name, &A.gone_parent);
		if (r == -2) {
			logmsg("--exit-if-gone: processes named '%s' run under different parents; cannot tell which one to watch",
			       A.gone_name);
			shutdown_and_restore("--exit-if-gone: ambiguous at start (refusing to start)", 1);
		}
		if (r != 1) {
			logmsg("--exit-if-gone: no running process '%s' whose parent is not itself '%s' (%s); is KOReader running?",
			       A.gone_name, A.gone_name, r == -1 ? "cannot read /proc" : "none found");
			shutdown_and_restore("--exit-if-gone: process not running at start (refusing to start)", 1);
		}
		{
			char pp[16], comm[64];
			snprintf(pp, sizeof pp, "%d", A.gone_parent);
			if (proc_read(pp, "comm", comm, sizeof comm) <= 0)
				snprintf(comm, sizeof comm, "?");
			comm[strcspn(comm, "\n")] = 0;
			logmsg("--exit-if-gone: watching live '%s' processes whose parent is pid %d (%s)",
			       A.gone_name, A.gone_parent, comm);
		}
		A.next_gone_poll = now_ms() + GONE_POLL_MS;
	}

	if (A.src == SRC_EVENT) {
		if (touch_open(&A.t, A.input) < 0)
			shutdown_and_restore("cannot use touch device", 1);
	} else if (A.src == SRC_FIFO) {
		A.mode = A.tap_click ? MODE_DEFAULT : MODE_TABLET;
		tap_init(&A.tap, A.mode == MODE_MOUSE, A.mouse_gain);
		if (A.tap_click) {               /* legacy: mode records are no-ops */
			fifo_ctl_hook = run_set_mode;
			fifo_cmd_hook = run_cmd;
		}
		if (A.tap_click)
			logmsg("--tap-click: tap %d ms / %d units, click %d ms, double tap %d ms / %d units; mode %s until the plugin says otherwise; mouse gain %d%%",
			       TAP_MAX_MS, TAP_SLOP, TAP_CLICK_MS, DTAP_GAP_MS, DTAP_SLOP,
			       mode_name(A.mode), A.mouse_gain);
		if (fifo_start(&A.fifo, &A.t, A.range_x, A.range_y) < 0)
			shutdown_and_restore("cannot create/open the touch FIFO", 1);
	}
	make_report(A.report, 0, 0, 0);

	if (A.power) {
		A.power_fd = open(A.power, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
		if (A.power_fd < 0)
			logmsg("warning: cannot open power device %s: %s (power-button exit disabled)",
			       A.power, strerror(errno));
	}

	/* 1. ep0: descriptors, then strings. After the strings the kernel
	 *    creates ep1 and the function is "ready" (UDC may be bound now). */
	snprintf(path, sizeof path, "%s/ep0", A.ffs_dir);
	A.ep0 = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
	if (A.ep0 < 0) {
		logmsg("open %s: %s", path, strerror(errno));
		shutdown_and_restore("cannot open ep0", 1);
	}
	len = build_descriptors(blob);
	if (ep0_write_blob(blob, len, "descriptors") < 0)
		shutdown_and_restore("descriptors rejected (EINVAL = blob wrong)", 1);
	len = build_strings(blob);
	if (ep0_write_blob(blob, len, "strings") < 0)
		shutdown_and_restore("strings rejected", 1);

	/* 2. ep1 (interrupt IN) */
	snprintf(path, sizeof path, "%s/ep1", A.ffs_dir);
	A.ep1 = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
	if (A.ep1 < 0) {
		logmsg("open %s: %s", path, strerror(errno));
		shutdown_and_restore("cannot open ep1", 1);
	}

	/* 3. AIO context + eventfd for ep1 completions */
	A.efd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
	if (A.efd < 0 || sys_io_setup(4, &A.ctx) < 0) {
		logmsg("eventfd/io_setup: %s", strerror(errno));
		shutdown_and_restore("AIO setup failed", 1);
	}
	logmsg("ready: descriptors written, ep1 open; waiting for BIND/ENABLE");

	/* 4. main loop: everything non-blocking, poll() with a 100 ms tick */
	A.next_udc_poll = now_ms() + UDC_POLL_MS;
	for (;;) {
		struct pollfd p[6];
		int np = 0, i_ep0 = -1, i_efd, i_t = -1, i_pw = -1;
		int timeout = 100;
		int64_t now = now_ms();

		if (stop_signal) {
			char why[48];
			snprintf(why, sizeof why, "signal %d", (int)stop_signal);
			shutdown_and_restore(why, 0);
		}

		/* ep0 is skipped while backing off (see ep0_start_backoff) */
		if (now >= A.ep0_backoff_until) {
			i_ep0 = np; p[np].fd = A.ep0; p[np++].events = POLLIN;
		} else if (A.ep0_backoff_until - now < timeout) {
			timeout = (int)(A.ep0_backoff_until - now);
		}
		i_efd = np; p[np].fd = A.efd;  p[np++].events = POLLIN;
		if (A.src == SRC_EVENT) {
			i_t = np; p[np].fd = A.t.fd; p[np++].events = POLLIN;
		} else if (A.src == SRC_FIFO) {
			/* a failed (re)open schedules its own retry; after
			 * FIFO_OPEN_MAX_FAILS the FIFO is given up (USB stays) */
			if (!A.fifo.disabled && A.t.fd < 0 && now >= A.fifo.skip_until)
				fifo_open(&A.fifo, &A.t, now);   /* retry a failed reopen */
			if (A.t.fd >= 0 && now >= A.fifo.skip_until) {
				i_t = np; p[np].fd = A.t.fd; p[np++].events = POLLIN;
			}
			timeout = fifo_timeout(&A.fifo, &A.t, now, timeout);
			if (A.tap_click)
				timeout = tap_timeout(&A.tap, now, timeout);
		} else {                          /* SRC_SYNTH: next 50 ms step */
			int step = synth_next_step_ms(now - A.t_start);
			if (step < timeout) timeout = step;
		}
		if (A.power_fd >= 0) { i_pw = np; p[np].fd = A.power_fd; p[np++].events = POLLIN; }

		if (poll(p, (nfds_t)np, timeout) < 0) {
			if (errno != EINTR) {
				logmsg("poll: %s", strerror(errno));
				shutdown_and_restore("poll failed", 1);
			}
			continue;        /* revents are not valid after EINTR */
		}
		if (i_ep0 >= 0 && (p[i_ep0].revents & POLLIN)) handle_ep0();
		if (p[i_efd].revents & POLLIN)  ep1_reap();
		if (A.src == SRC_EVENT) {
			if (p[i_t].revents & POLLIN)
				handle_touch();
			if ((p[i_t].revents & (POLLERR | POLLHUP | POLLNVAL)))
				shutdown_and_restore("touch device went away", 1);
		} else if (A.src == SRC_FIFO) {
			/* a writer exiting only lifts the pen; never a teardown */
			if (i_t >= 0 && p[i_t].revents)
				fifo_service(&A.fifo, &A.t, p[i_t].revents, touch_emit);
			fifo_timers(&A.fifo, &A.t, now_ms(), touch_emit);
			if (A.tap_click)
				tap_tick(&A.tap, &run_out, now_ms());   /* click release */
		} else {
			synth_tick(now_ms());
			if (A.syn_seconds > 0 &&
			    now_ms() - A.t_start >= (int64_t)A.syn_seconds * 1000)
				shutdown_and_restore("--synthetic-seconds elapsed", 0);
		}
		if (i_pw >= 0 && A.power_fd >= 0) {
			if (p[i_pw].revents & POLLIN)
				handle_power();
			else if (p[i_pw].revents & (POLLERR | POLLHUP | POLLNVAL))
				power_drop("error/hangup");
		}

		ep1_check_timeout();
		ep1_try_send();

		/* --exit-if-gone: KOReader crashed/exited -> koreader.sh resumes
		 * volumd while our gadget is out: restore now */
		if (A.gone_name && now_ms() >= A.next_gone_poll) {
			int found = gone_count(A.gone_name, A.gone_parent);
			A.next_gone_poll = now_ms() + GONE_POLL_MS;
			if (found == 0)
				logmsg("--exit-if-gone: no live process '%s' under parent pid %d (miss %d)",
				       A.gone_name, A.gone_parent, A.gone_misses + 1);
			if (gone_update(&A.gone_misses, found))
				shutdown_and_restore("--exit-if-gone: process is gone", 0);
		}

		/* Secondary unplug detection: once configured, the UDC state
		 * going back to "not attached" means the cable is out. */
		if (A.was_configured && now_ms() >= A.next_udc_poll) {
			char st[64];
			A.next_udc_poll = now_ms() + UDC_POLL_MS;
			if (read_udc_state(st, sizeof st) == 0 &&
			    strcmp(st, "not attached") == 0)
				shutdown_and_restore("UDC state is 'not attached'", 0);
		}
	}
}

/* ======================================================================== */
/* main                                                                     */
/* ======================================================================== */

static void usage(void)
{
	fprintf(stderr,
		"usage:\n"
		"  kusbtab --dump-descriptors\n"
		"  kusbtab --selftest [--input /dev/input/event1] [--seconds 10]\n"
		"  kusbtab --selftest --synthetic [--synthetic-click-every 5] [--seconds 10]\n"
		"  kusbtab --selftest --touch-src /tmp/kusbtab.fifo [--touch-range 1235 1647] [--tap-click] [--seconds 10]\n"
		"  kusbtab --ffs /dev/ffs SOURCE [--power /dev/input/event0 | --no-power]\n"
		"          --restore /tmp/restore.sh [--exit-if-gone reader.lua]\n"
		"    SOURCE (one of):\n"
		"      --input /dev/input/event1   (default; not usable while KOReader grabs it)\n"
		"      --synthetic [--synthetic-seconds 0] [--synthetic-click-every 5]\n"
		"      --touch-src /tmp/kusbtab.fifo [--touch-range 1235 1647]\n"
		"          [--tap-click [--mouse-gain 100]]   (tap = click; Tablet/Mousepad\n"
		"          picked by the plugin's mode record, default Mousepad)\n"
		"  orientation: [--swap-xy] [--invert-x] [--invert-y]\n");
}

/* non-negative decimal int, or -1 */
static int parse_uint(const char *s)
{
	char *end;
	long v;
	if (!s || !*s)
		return -1;
	errno = 0;
	v = strtol(s, &end, 10);
	if (*end || errno || v < 0 || v > 1000000)
		return -1;
	return (int)v;
}

#ifndef KUSBTAB_NO_MAIN
int main(int argc, char **argv)
{
	int i, mode_dump = 0, mode_selftest = 0, seconds = 10;
	int synthetic = 0, input_given = 0, range_given = 0, no_power = 0, gain_given = 0;

#ifdef __arm__
	/* Layouts this program relies on, for the 32-bit ARM build. */
	_Static_assert(sizeof(struct input_event) == 16, "input_event must be 16 bytes on ARM32");
	_Static_assert(sizeof(struct usb_functionfs_event) == 12, "ffs event must be 12 bytes");
	_Static_assert(sizeof(struct kernel_old_ts) == 8, "legacy io_getevents timespec is 8 bytes on ARM32");
	/* the FIFO wire record is exactly the armhf struct input_event */
	_Static_assert(sizeof(struct input_event) == FIFO_REC_LEN, "FIFO record = armhf input_event");
#endif

	A.input = "/dev/input/event1";
	A.restore = DEFAULT_RESTORE;
	A.src = SRC_EVENT;
	A.syn_click_every = 5;
	A.syn_seconds = 0;
	A.range_x = DEFAULT_RANGE_X;
	A.range_y = DEFAULT_RANGE_Y;
	A.mode = MODE_TABLET;
	A.mouse_gain = MOUSE_GAIN_DEFAULT;
	for (i = 1; i < argc; i++) {
		const char *a = argv[i];
		const char *next = (i + 1 < argc) ? argv[i + 1] : NULL;
		const char *next2 = (i + 2 < argc) ? argv[i + 2] : NULL;
		if (!strcmp(a, "--dump-descriptors")) mode_dump = 1;
		else if (!strcmp(a, "--selftest")) mode_selftest = 1;
		else if (!strcmp(a, "--swap-xy")) opt_swap_xy = 1;
		else if (!strcmp(a, "--invert-x")) opt_invert_x = 1;
		else if (!strcmp(a, "--invert-y")) opt_invert_y = 1;
		else if (!strcmp(a, "--synthetic")) synthetic = 1;
		else if (!strcmp(a, "--no-power")) no_power = 1;
		else if (!strcmp(a, "--tap-click")) A.tap_click = 1;
		else if (next && !strcmp(a, "--mouse-gain")) {
			A.mouse_gain = parse_uint(next);
			if (A.mouse_gain < 25 || A.mouse_gain > 1000) {
				fprintf(stderr, "kusbtab: --mouse-gain takes 25..1000 (percent)\n");
				return 2;
			}
			gain_given = 1;
			i++;
		}
		else if (next && !strcmp(a, "--ffs")) { A.ffs_dir = next; i++; }
		else if (next && !strcmp(a, "--input")) { A.input = next; input_given = 1; i++; }
		else if (next && !strcmp(a, "--power")) { A.power = next; i++; }
		else if (next && !strcmp(a, "--restore")) { A.restore = next; i++; }
		else if (next && !strcmp(a, "--touch-src")) { A.fifo.path = next; i++; }
		else if (next && !strcmp(a, "--exit-if-gone")) { A.gone_name = next; i++; }
		else if (next && !strcmp(a, "--seconds")) {
			if ((seconds = parse_uint(next)) < 0) { usage(); return 2; }
			i++;
		} else if (next && !strcmp(a, "--synthetic-seconds")) {
			if ((A.syn_seconds = parse_uint(next)) < 0) { usage(); return 2; }
			i++;
		} else if (next && !strcmp(a, "--synthetic-click-every")) {
			if ((A.syn_click_every = parse_uint(next)) < 0) { usage(); return 2; }
			i++;
		} else if (next2 && !strcmp(a, "--touch-range")) {
			A.range_x = parse_uint(next);
			A.range_y = parse_uint(next2);
			if (A.range_x < 1 || A.range_y < 1) { usage(); return 2; }
			range_given = 1;
			i += 2;
		}
		else { usage(); return 2; }
	}

	if (mode_dump)
		return dump_descriptors();

	/* exactly one touch source */
	if ((synthetic && (A.fifo.path || input_given)) || (A.fifo.path && input_given)) {
		fprintf(stderr, "kusbtab: --input, --synthetic and --touch-src exclude each other\n");
		return 2;
	}
	if (range_given && !A.fifo.path) {
		fprintf(stderr, "kusbtab: --touch-range only applies to --touch-src (event1 is queried with EVIOCGABS)\n");
		return 2;
	}
	if (A.tap_click && !A.fifo.path) {
		/* needs the plugin's 50 ms keepalive frames (evdev is silent
		 * while a finger is still); synthetic mode stays as it is */
		fprintf(stderr, "kusbtab: --tap-click only applies to --touch-src\n");
		return 2;
	}
	if (gain_given && !A.tap_click) {
		fprintf(stderr, "kusbtab: --mouse-gain needs --tap-click\n");
		return 2;
	}
	if (A.gone_name && (!*A.gone_name || strchr(A.gone_name, '/'))) {
		fprintf(stderr, "kusbtab: --exit-if-gone takes a process name (no '/')\n");
		return 2;
	}
	if (synthetic)
		A.src = SRC_SYNTH;
	else if (A.fifo.path)
		A.src = SRC_FIFO;
	if (no_power)
		A.power = NULL;

	log_open();

	/* PC test hook for --exit-if-gone (fake /proc tree). Like the scripts'
	 * hooks it is IGNORED whenever /lib/modules/4.9.77-lab126 exists (the
	 * Kindle), and also if that check itself fails (fail closed). */
	{
		const char *pr = getenv("KUSBTAB_PROCROOT");
		if (pr) {
			struct stat st;
			if (lstat("/lib/modules/4.9.77-lab126", &st) == 0 || errno != ENOENT)
				logmsg("WARNING: on the Kindle: KUSBTAB_PROCROOT IGNORED");
			else if (*pr) {
				proc_root = pr;
				logmsg("TEST HOOK: --exit-if-gone reads %s instead of /proc", pr);
			}
		}
	}

	if (mode_selftest) {
		if (seconds <= 0)
			seconds = 10;
		if (A.src == SRC_SYNTH)
			return synth_selftest(seconds, A.syn_click_every);
		if (A.src == SRC_FIFO)
			return fifo_selftest(A.fifo.path, A.range_x, A.range_y, seconds,
					     A.tap_click, A.mouse_gain);
		return selftest(A.input, seconds);
	}

	if (!A.ffs_dir) {
		usage();
		return 2;
	}
	return run();
}
#endif
