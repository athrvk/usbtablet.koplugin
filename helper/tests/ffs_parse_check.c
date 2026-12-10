/*
 * ffs_parse_check.c - PC-only check that kusbtab's blobs pass f_fs.c parsing.
 *
 * It #includes kusbtab.c (with main() disabled) so the SAME builder code that
 * runs on the Kindle produces the bytes checked here. The parsing functions
 * below are a straight transcription of these functions from the device
 * kernel source (~/kbuild/drivers/usb/gadget/function/f_fs.c, 4.9.77-lab126):
 *   __ffs_data_got_descs()   (incl. the vendor "skip_os_desc" change)
 *   ffs_do_descs()
 *   ffs_do_single_desc()
 *   __ffs_data_do_entity()
 *   __ffs_data_got_strings() (validation part)
 * plus a small HID report-descriptor walker (collections balanced, report
 * IDs 1, 2 and 3 only, each report's input bits == its length minus the ID
 * byte, round 8/10) and (round 10) a full HID item parser that checks every
 * top-level collection: usages, report IDs, field positions, logical /
 * physical ranges, units (Microsoft's mandatory pen usages), no feature
 * reports, and the round-8 bytes unchanged.
 *
 * Build & run (native):  gcc -Wall -Wextra -o check tests/ffs_parse_check.c && ./check
 * Exit code 0 = all checks passed.
 */
#define KUSBTAB_NO_MAIN
#include "../kusbtab.c"

static int fails;
#define CHECK(c, ...) do { if (!(c)) { printf("FAIL: " __VA_ARGS__); printf("\n"); fails++; } \
                           else { printf("ok:   " __VA_ARGS__); printf("\n"); } } while (0)

static uint32_t le32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }

/* ---- transcription of the kernel logic (simplified types) ---- */
enum ent { E_DESCRIPTOR, E_INTERFACE, E_STRING, E_ENDPOINT };
struct helper { unsigned interfaces_count, eps_count; };
struct ffs { unsigned eps_count, interfaces_count, strings_count; uint8_t eps_addrmap[16]; };
static struct ffs F;

static int do_entity(enum ent type, uint8_t *valuep, const uint8_t *desc, struct helper *h)
{
	switch (type) {
	case E_DESCRIPTOR: break;
	case E_INTERFACE:
		if (*valuep >= h->interfaces_count) h->interfaces_count = *valuep + 1;
		break;
	case E_STRING:
		if (*valuep > F.strings_count) F.strings_count = *valuep;
		break;
	case E_ENDPOINT:
		h->eps_count++;
		if (h->eps_count >= 15) return -EINVAL;
		if (!F.eps_count && !F.interfaces_count)
			F.eps_addrmap[h->eps_count] = desc[2];
		else if (F.eps_addrmap[h->eps_count] != desc[2])
			return -EINVAL;
		break;
	}
	return 0;
}

static int do_single_desc(uint8_t *data, unsigned len, struct helper *h)
{
	uint8_t length, v;
	if (len < 2) return -EINVAL;
	length = data[0];
	if (len < length) return -EINVAL;
	switch (data[1]) {
	case 1: case 2: case 3: case 6: return -EINVAL;  /* reserved for gadget */
	case 4:   /* interface */
		if (length != 9) return -EINVAL;
		v = data[2]; if (do_entity(E_INTERFACE, &v, data, h) < 0) return -EINVAL;
		if (data[8]) { v = data[8]; if (!v || do_entity(E_STRING, &v, data, h) < 0) return -EINVAL; }
		break;
	case 5:   /* endpoint */
		if (length != 7 && length != 9) return -EINVAL;
		v = data[2]; if (!(v & 0x0f)) return -EINVAL;
		if (do_entity(E_ENDPOINT, &v, data, h) < 0) return -EINVAL;
		break;
	case 0x21: /* HID: sizeof(struct hid_descriptor) == 9 */
		if (length != 9) return -EINVAL;
		break;
	default:
		return -EINVAL;  /* nothing else used by us */
	}
	return length;
}

static int do_descs(unsigned count, uint8_t *data, unsigned len, struct helper *h)
{
	const unsigned _len = len;
	unsigned num = 0;
	for (;;) {
		int ret;
		if (num == count) return (int)(_len - len);
		ret = do_single_desc(data, len, h);
		if (ret < 0) return ret;
		len -= (unsigned)ret; data += ret; ++num;
	}
}

static int got_descs(uint8_t *data, size_t len)
{
	unsigned counts[3], flags, os_descs_count = 0, i;
	uint8_t *raw;
	if (le32(data + 4) != len) return -1;
	if (le32(data) != FUNCTIONFS_DESCRIPTORS_MAGIC_V2) return -2;
	flags = le32(data + 8);
	if (flags & ~(1u|2u|4u|8u|0x10u|0x20u|0x40u|0x80u)) return -3;
	data += 12; len -= 12;
	if (flags & FUNCTIONFS_EVENTFD) return -4;      /* we never set it */
	for (i = 0; i < 3; ++i) {
		if (!(flags & (1u << i))) counts[i] = 0;
		else if (len < 4) return -5;
		else { counts[i] = le32(data); data += 4; len -= 4; }
	}
	if (flags & (1u << i)) { if (len < 4) return -6; os_descs_count = le32(data); data += 4; len -= 4; }
	raw = data;
	for (i = 0; i < 3; ++i) {
		struct helper h = { 0, 0 };
		int ret;
		if (!counts[i]) continue;
		ret = do_descs(counts[i], data, (unsigned)len, &h);
		if (ret < 0) return -7;
		if (!F.eps_count && !F.interfaces_count) {
			F.eps_count = h.eps_count; F.interfaces_count = h.interfaces_count;
		} else if (F.eps_count != h.eps_count || F.interfaces_count != h.interfaces_count) {
			return -8;
		}
		data += ret; len -= (size_t)ret;
	}
	if (os_descs_count) { len = 0; }              /* vendor skip_os_desc */
	if (raw == data || len) return -9;           /* leftover bytes */
	return 0;
}

static int got_strings(const uint8_t *data, size_t len)
{
	uint32_t str_count, lang_count;
	if (len < 16 || le32(data) != FUNCTIONFS_STRINGS_MAGIC || le32(data + 4) != len) return -1;
	str_count = le32(data + 8); lang_count = le32(data + 12);
	if (!str_count != !lang_count) return -2;
	if (str_count < F.strings_count) return -3;
	if (!F.strings_count) return 0;               /* our case */
	return -4;                                    /* not exercised */
}

/* ---- HID report descriptor walker ---- */
/* Round 8: report IDs. bits_out[id] = input bits of report `id` (ID byte
 * not counted); bits before any Report ID item go to bits_out[0]. Also
 * fails if a Report ID item appears outside a top-level collection start
 * position (must follow Collection(Application) at depth 1) or an ID is
 * used twice. */
static int hid_walk(const uint8_t *d, size_t n, unsigned *bits_out)
{
	size_t i = 0;
	int depth = 0, id = 0, seen[256] = { 0 };
	unsigned rsize = 0, rcount = 0;
	memset(bits_out, 0, 256 * sizeof *bits_out);
	while (i < n) {
		uint8_t pfx = d[i];
		unsigned sz = pfx & 3, val = 0, k;
		if (sz == 3) sz = 4;
		if (pfx == 0xFE) return -1;               /* long items unused */
		if (i + 1 + sz > n) return -2;
		for (k = 0; k < sz; k++) val |= (unsigned)d[i + 1 + k] << (8 * k);
		switch (pfx & 0xFC) {
		case 0x74: rsize = val; break;            /* Report Size */
		case 0x94: rcount = val; break;           /* Report Count */
		case 0x84:                                /* Report ID */
			if (val == 0 || val > 255 || seen[val] || depth != 1) return -3;
			seen[val] = 1; id = (int)val; break;
		case 0x80: bits_out[id] += rsize * rcount; break; /* Input */
		case 0xA0: depth++; break;                /* Collection */
		case 0xC0: depth--; if (depth < 0) return -4; break;
		}
		i += 1 + sz;
	}
	if (depth != 0) return -5;
	return 0;
}

/* ---- round 10: a real HID report-descriptor parser (HID 1.11 6.2.2) ----
 * Global items (usage page, logical/physical min/max, unit, exponent, size,
 * count, report ID) persist across main items AND collections, local items
 * (usage, usage min/max) are cleared after every main item, exactly like
 * the host parsers. Every Input/Output/Feature field is recorded with its
 * top-level collection, report ID, bit offset in the report (ID byte not
 * counted), usages and the globals in effect, so leaks from an earlier
 * collection would show up as wrong ranges. */
struct hfield {
	int tlc, id, kind;           /* kind: 0x80 Input, 0x90 Output, 0xB0 Feature */
	unsigned flags, bitpos, size, count;
	uint32_t usage[16]; int nusage;
	int32_t lmin, lmax, pmin, pmax;
	uint32_t unit; int uexp;
};
struct htlc { uint32_t usage; int id; uint32_t phys_usage; };
static struct hfield HF[64]; static int NHF;
static struct htlc HT[8]; static int NHT;

static int32_t sval(uint32_t v, unsigned sz)
{
	if (sz == 1) return (int8_t)v;
	if (sz == 2) return (int16_t)v;
	return (int32_t)v;
}

static int hid_parse(const uint8_t *d, size_t n)
{
	size_t i = 0;
	int depth = 0, id = 0, tlc = -1;
	uint32_t page = 0, unit = 0; int uexp = 0;
	int32_t lmin = 0, lmax = 0, pmin = 0, pmax = 0;
	unsigned rsize = 0, rcount = 0, bitpos[256] = { 0 };
	uint32_t usage[16]; int nus = 0; uint32_t umin = 0; int have_min = 0;
	NHF = NHT = 0;
	while (i < n) {
		uint8_t pfx = d[i];
		unsigned sz = pfx & 3, k; uint32_t v = 0;
		if (sz == 3) sz = 4;
		if (pfx == 0xFE || i + 1 + sz > n) return -1;
		for (k = 0; k < sz; k++) v |= (uint32_t)d[i + 1 + k] << (8 * k);
		switch (pfx & 0xFC) {
		/* global */
		case 0x04: page = v; break;
		case 0x14: lmin = sval(v, sz); break;
		case 0x24: lmax = sz < 4 && lmin >= 0 ? (int32_t)v : sval(v, sz); break;
		case 0x34: pmin = sval(v, sz); break;
		case 0x44: pmax = sz < 4 && pmin >= 0 ? (int32_t)v : sval(v, sz); break;
		case 0x54: uexp = (v & 8) ? (int)(v & 0xF) - 16 : (int)(v & 0xF); break;
		case 0x64: unit = v; break;
		case 0x74: rsize = v; break;
		case 0x84:
			if (depth != 1 || !v || v > 255) return -2;
			id = (int)v;
			if (tlc >= 0) HT[tlc].id = id;
			break;
		case 0x94: rcount = v; break;
		/* local */
		case 0x08: if (nus < 16) usage[nus++] = sz == 4 ? v : (page << 16 | v); break;
		case 0x18: umin = sz == 4 ? v : (page << 16 | v); have_min = 1; break;
		case 0x28: { uint32_t u, umax = sz == 4 ? v : (page << 16 | v);
			if (!have_min) return -3;
			for (u = umin; u <= umax && nus < 16; u++) usage[nus++] = u;
			have_min = 0; break; }
		/* main */
		case 0xA0:
			if (depth == 0) {
				if (NHT >= 8 || v != 1) return -4;   /* TLC must be Application */
				tlc = NHT++;
				HT[tlc].usage = nus ? usage[0] : 0;
				HT[tlc].id = 0; HT[tlc].phys_usage = 0;
			} else if (depth == 1 && v == 0 && tlc >= 0 && nus) {
				HT[tlc].phys_usage = usage[0];
			}
			depth++; nus = 0; have_min = 0; break;
		case 0xC0: if (--depth < 0) return -5; nus = 0; break;
		case 0x80: case 0x90: case 0xB0: {
			struct hfield *f;
			if (NHF >= 64 || tlc < 0) return -6;
			f = &HF[NHF++];
			f->tlc = tlc; f->id = id; f->kind = pfx & 0xFC; f->flags = v;
			f->bitpos = bitpos[id]; f->size = rsize; f->count = rcount;
			memcpy(f->usage, usage, sizeof usage); f->nusage = nus;
			f->lmin = lmin; f->lmax = lmax; f->pmin = pmin; f->pmax = pmax;
			f->unit = unit; f->uexp = uexp;
			if (f->kind == 0x80) bitpos[id] += rsize * rcount;
			nus = 0; have_min = 0; break; }
		default:
			if ((pfx & 0x0C) == 0x0C) return -7;     /* reserved/long */
			break;
		}
		i += 1 + sz;
	}
	return depth == 0 ? 0 : -8;
}

/* the data field (Input, not constant) of collection tlc carrying usage u;
 * *bit = its bit position (ID byte not counted); NULL if none */
static const struct hfield *hfind(int tlc, uint32_t u, unsigned *bit)
{
	int i, k;
	for (i = 0; i < NHF; i++) {
		const struct hfield *f = &HF[i];
		if (f->tlc != tlc || f->kind != 0x80 || (f->flags & 1)) continue;
		for (k = 0; k < f->nusage && k < (int)f->count; k++)
			if (f->usage[k] == u) { *bit = f->bitpos + (unsigned)k * f->size; return f; }
		/* fewer usages than count: the last usage repeats */
		if (f->nusage && f->nusage < (int)f->count && f->usage[f->nusage - 1] == u) {
			*bit = f->bitpos + (unsigned)(f->nusage - 1) * f->size; return f;
		}
	}
	return NULL;
}

/* the round-8 descriptor (Tablet + Mousepad), from --dump-descriptors of
 * the round-9 build: Pen mode must leave these bytes untouched */
static const uint8_t round8_desc[107] = {
	0x05,0x01,0x09,0x02,0xa1,0x01,0x85,0x01,0x09,0x01,0xa1,0x00,0x05,0x09,0x19,0x01,
	0x29,0x01,0x15,0x00,0x25,0x01,0x95,0x01,0x75,0x01,0x81,0x02,0x95,0x01,0x75,0x07,
	0x81,0x03,0x05,0x01,0x09,0x30,0x09,0x31,0x15,0x00,0x26,0xff,0x7f,0x75,0x10,0x95,
	0x02,0x81,0x02,0xc0,0xc0,0x05,0x01,0x09,0x02,0xa1,0x01,0x85,0x02,0x09,0x01,0xa1,
	0x00,0x05,0x09,0x19,0x01,0x29,0x01,0x15,0x00,0x25,0x01,0x95,0x01,0x75,0x01,0x81,
	0x02,0x95,0x01,0x75,0x07,0x81,0x03,0x05,0x01,0x09,0x30,0x09,0x31,0x16,0x01,0x80,
	0x26,0xff,0x7f,0x75,0x10,0x95,0x02,0x81,0x06,0xc0,0xc0,
};

static void check_collections(void)
{
	const struct hfield *f;
	unsigned b = 0, t;
	int i, r = hid_parse(hid_report_desc, sizeof hid_report_desc);
	uint32_t GD = 0x10000, DIG = 0xD0000, BTN = 0x90000;

	CHECK(r == 0, "HID parser (globals/locals per HID 1.11): descriptor parses (ret %d)", r);
	CHECK(sizeof hid_report_desc > sizeof round8_desc &&
	      memcmp(hid_report_desc, round8_desc, sizeof round8_desc) == 0,
	      "the first %zu bytes (Tablet ID 1 + Mousepad ID 2) are byte for byte the round-8 descriptor",
	      sizeof round8_desc);
	CHECK(NHT == 3, "exactly 3 top-level collections (%d)", NHT);
	CHECK(HT[0].usage == (GD | 2) && HT[0].id == 1 && HT[0].phys_usage == (GD | 1),
	      "TLC 0: Generic Desktop / Mouse, report ID 1, Pointer physical collection");
	CHECK(HT[1].usage == (GD | 2) && HT[1].id == 2 && HT[1].phys_usage == (GD | 1),
	      "TLC 1: Generic Desktop / Mouse, report ID 2, Pointer physical collection");
	CHECK(HT[2].usage == (DIG | 2) && HT[2].id == 3 && HT[2].phys_usage == (DIG | 0x20),
	      "TLC 2: Digitizer / Pen, report ID 3, Stylus physical collection");
	for (i = 0, t = 0; i < NHF; i++)
		if (HF[i].kind != 0x80) t++;
	CHECK(t == 0, "no Output or Feature items at all (no GET/SET_FEATURE obligations): %u", t);
	for (i = 0, t = 0; i < NHF; i++)
		if (HF[i].id != HT[HF[i].tlc].id) t++;
	CHECK(t == 0, "every field belongs to its collection's report ID");

	/* TLC 0: absolute mouse */
	f = hfind(0, BTN | 1, &b);
	CHECK(f && b == 0 && f->size == 1 && f->lmin == 0 && f->lmax == 1 && !(f->flags & 4), "ID 1: Button 1 at bit 0");
	f = hfind(0, GD | 0x30, &b);
	CHECK(f && b == 8 && f->size == 16 && f->lmin == 0 && f->lmax == 32767 && !(f->flags & 4), "ID 1: X 16-bit absolute 0..32767 at bit 8");
	f = hfind(0, GD | 0x31, &b);
	CHECK(f && b == 24 && f->size == 16 && f->lmin == 0 && f->lmax == 32767 && !(f->flags & 4), "ID 1: Y 16-bit absolute 0..32767 at bit 24");
	/* TLC 1: relative mouse */
	f = hfind(1, BTN | 1, &b);
	CHECK(f && b == 0 && f->size == 1, "ID 2: Button 1 at bit 0");
	f = hfind(1, GD | 0x30, &b);
	CHECK(f && b == 8 && f->size == 16 && f->lmin == -32767 && f->lmax == 32767 && (f->flags & 4), "ID 2: X 16-bit RELATIVE -32767..32767 at bit 8");
	f = hfind(1, GD | 0x31, &b);
	CHECK(f && b == 24 && f->size == 16 && f->lmin == -32767 && f->lmax == 32767 && (f->flags & 4), "ID 2: Y 16-bit RELATIVE -32767..32767 at bit 24");
	/* TLC 2: pen, Microsoft's mandatory usages + Tip Pressure */
	f = hfind(2, DIG | 0x42, &b);
	CHECK(f && f->size == 1 && f->lmin == 0 && f->lmax == 1 && (1u << b) == PEN_TIP, "ID 3: Tip Switch (mandatory), 1 bit = PEN_TIP");
	f = hfind(2, DIG | 0x44, &b);
	CHECK(f && f->size == 1 && (1u << b) == PEN_BARREL, "ID 3: Barrel Switch (mandatory), 1 bit = PEN_BARREL");
	f = hfind(2, DIG | 0x32, &b);
	CHECK(f && f->size == 1 && f->lmin == 0 && f->lmax == 1 && (1u << b) == PEN_INRANGE, "ID 3: In Range (mandatory), 1 bit = PEN_INRANGE");
	f = hfind(2, GD | 0x30, &b);
	CHECK(f && b == 8 && f->size == 16 && f->lmin == 0 && f->lmax == 32767 && !(f->flags & 4) &&
	      f->pmin == 0 && f->pmax == PEN_PHYS_X && f->unit == 0x13 && f->uexp == -3,
	      "ID 3: X (mandatory) 16-bit abs 0..32767 at bit 8, physical 0..%d, unit 0x13 inch, exponent -3 (got %d..%d, phys %d..%d, unit 0x%x, exp %d)",
	      PEN_PHYS_X, f ? f->lmin : 0, f ? f->lmax : 0, f ? f->pmin : 0, f ? f->pmax : 0, f ? f->unit : 0, f ? f->uexp : 0);
	f = hfind(2, GD | 0x31, &b);
	CHECK(f && b == 24 && f->size == 16 && f->lmin == 0 && f->lmax == 32767 && !(f->flags & 4) &&
	      f->pmin == 0 && f->pmax == PEN_PHYS_Y && f->unit == 0x13 && f->uexp == -3,
	      "ID 3: Y (mandatory) 16-bit abs 0..32767 at bit 24, physical 0..%d, inch, exponent -3", PEN_PHYS_Y);
	f = hfind(2, DIG | 0x30, &b);
	CHECK(f && b == 40 && f->size == 16 && f->lmin == 0 && f->lmax == PEN_PRESSURE_MAX && f->unit == 0 && f->uexp == 0 &&
	      f->pmax == 0, "ID 3: Tip Pressure 16-bit 0..%d at bit 40, no unit, no physical range", PEN_PRESSURE_MAX);
	CHECK(PEN_PHYS_X == 1236 * 1000 / 300 && PEN_PHYS_Y == 1648 * 1000 / 300,
	      "physical size = 1236 x 1648 px at 300 ppi in 1/1000 inch (%d x %d)", PEN_PHYS_X, PEN_PHYS_Y);
	CHECK(32767 * 1000 / PEN_PHYS_X >= 150 && 32767 * 1000 / PEN_PHYS_Y >= 150,
	      "resolution >= 150 dpi (Microsoft): %d x %d counts per inch",
	      32767 * 1000 / PEN_PHYS_X, 32767 * 1000 / PEN_PHYS_Y);
	{
		unsigned bits[4] = { 0 };
		for (i = 0; i < NHF; i++)
			bits[HF[i].id & 3] += HF[i].size * HF[i].count;
		CHECK(bits[0] == 0 && bits[1] == (REPORT_LEN - 1) * 8 && bits[2] == (REL_REPORT_LEN - 1) * 8 &&
		      bits[3] == (PEN_REPORT_LEN - 1) * 8,
		      "report sizes incl. padding: ID1 %u, ID2 %u, ID3 %u bits (= lengths 6, 6, 8 minus the ID byte)",
		      bits[1], bits[2], bits[3]);
	}
	CHECK(EP_MAXPACKET >= PEN_REPORT_LEN && REPORT_MAX >= PEN_REPORT_LEN, "wMaxPacketSize %d and REPORT_MAX %d >= pen report %d",
	      EP_MAXPACKET, REPORT_MAX, PEN_REPORT_LEN);
	{
		uint8_t rr[REPORT_MAX];
		make_pen_report(rr, PEN_TIP | PEN_INRANGE, 0x1234, 0x5678);
		CHECK(rr[0] == 3 && rr[1] == 0x05 && rr[2] == 0x34 && rr[3] == 0x12 && rr[4] == 0x78 && rr[5] == 0x56 &&
		      (rr[6] | rr[7] << 8) == PEN_PRESSURE && report_len(rr) == 8 && report_id(rr) == 3 &&
		      report_state(rr) == (PEN_TIP | PEN_INRANGE), "pen report layout: 03 05 X X Y Y P P, pressure %d while the tip is down", PEN_PRESSURE);
		make_pen_report(rr, PEN_INRANGE, 1, 2);
		CHECK(rr[1] == PEN_INRANGE && rr[6] == 0 && rr[7] == 0, "pen report: hover = in range only, pressure 0");
		make_pen_report(rr, 0xFF, 1, 2);
		CHECK(rr[1] == (PEN_TIP | PEN_BARREL | PEN_INRANGE), "pen report: padding bits never set (round 11: the barrel bit may be)");
		make_pen_report(rr, PEN_INRANGE | PEN_BARREL, 1, 2);
		CHECK(rr[1] == (PEN_INRANGE | PEN_BARREL) && report_state(rr) == (PEN_INRANGE | PEN_BARREL) && rr[6] == 0,
		      "pen report: barrel without the tip = an edge of its own, pressure 0");
		CHECK(PEN_PRESSURE > 0 && PEN_PRESSURE <= PEN_PRESSURE_MAX, "constant pressure inside the logical range");
	}
	/* negative: the parser sees a global leak (a pen block without its own
	 * Logical Minimum items would inherit -32767 from the relative mouse) */
	{
		uint8_t bad[sizeof hid_report_desc];
		size_t k, m = 0, removed = 0;
		for (k = 0; k < sizeof hid_report_desc; k++) {
			if (k >= sizeof round8_desc && k + 1 < sizeof hid_report_desc &&
			    hid_report_desc[k] == 0x15 && hid_report_desc[k + 1] == 0x00) {
				k++;                     /* drop "Logical Minimum (0)" */
				removed++;
				continue;
			}
			bad[m++] = hid_report_desc[k];
		}
		r = hid_parse(bad, m);
		f = hfind(2, GD | 0x30, &b);
		CHECK(r == 0 && removed >= 1 && f && f->lmin == -32767,
		      "negative: without the pen's Logical Minimum (0) items (%zu removed) the parser sees the leaked -32767", removed);
		hid_parse(hid_report_desc, sizeof hid_report_desc);
	}
}

int main(void)
{
	uint8_t d[128], s[32];
	size_t dl = build_descriptors(d), sl = build_strings(s);
	static unsigned bitsv[256];
	int r;

	CHECK(dl == 70, "descriptors blob length %zu == 70", dl);
	CHECK(le32(d + 4) == dl, "header length field %u == blob length", le32(d + 4));
	CHECK(le32(d + 12) == 3 && le32(d + 16) == 3, "fs_count=%u hs_count=%u (both 3)", le32(d + 12), le32(d + 16));
	r = got_descs(d, dl);
	CHECK(r == 0, "__ffs_data_got_descs transcription accepts blob (ret %d)", r);
	CHECK(F.interfaces_count == 1 && F.eps_count == 1, "1 interface, 1 endpoint (got %u, %u)",
	      F.interfaces_count, F.eps_count);
	CHECK(F.eps_addrmap[1] == 0x81, "ep1 address 0x%02x == 0x81", F.eps_addrmap[1]);
	CHECK(F.strings_count == 0, "no strings referenced (%u)", F.strings_count);
	r = got_strings(s, sl);
	CHECK(r == 0, "__ffs_data_got_strings transcription accepts strings blob (ret %d)", r);
	CHECK(d[29] == 9 && d[30] == 0x21 && (d[36] | d[37] << 8) == sizeof hid_report_desc,
	      "HID descriptor at offset 29, wDescriptorLength %u == report desc size %zu",
	      d[36] | d[37] << 8, sizeof hid_report_desc);
	CHECK((d[42] | d[43] << 8) >= REPORT_LEN && (d[42] | d[43] << 8) >= REL_REPORT_LEN &&
	      (d[67] | d[68] << 8) == (d[42] | d[43] << 8),
	      "wMaxPacketSize %u (FS) / %u (HS) >= both report lengths %d, %d",
	      d[42] | d[43] << 8, d[67] | d[68] << 8, REPORT_LEN, REL_REPORT_LEN);
	CHECK((d[61] | d[62] << 8) == sizeof hid_report_desc,
	      "HS HID descriptor wDescriptorLength %u == %zu too", d[61] | d[62] << 8, sizeof hid_report_desc);
	r = hid_walk(hid_report_desc, sizeof hid_report_desc, bitsv);
	CHECK(r == 0, "HID report descriptor items parse, collections balanced, report IDs unique and at top level (ret %d)", r);
	CHECK(bitsv[0] == 0, "no input field outside a report ID (%u bits)", bitsv[0]);
	CHECK(bitsv[REPORT_ID_ABS] == (REPORT_LEN - 1) * 8, "report ID 1 (absolute): %u bits == (REPORT_LEN-1)*8 (%d)",
	      bitsv[REPORT_ID_ABS], (REPORT_LEN - 1) * 8);
	CHECK(bitsv[REPORT_ID_REL] == (REL_REPORT_LEN - 1) * 8, "report ID 2 (relative): %u bits == (REL_REPORT_LEN-1)*8 (%d)",
	      bitsv[REPORT_ID_REL], (REL_REPORT_LEN - 1) * 8);
	CHECK(bitsv[REPORT_ID_PEN] == (PEN_REPORT_LEN - 1) * 8, "report ID 3 (pen): %u bits == (PEN_REPORT_LEN-1)*8 (%d)",
	      bitsv[REPORT_ID_PEN], (PEN_REPORT_LEN - 1) * 8);
	{
		unsigned k, others = 0;
		for (k = 4; k < 256; k++) others += bitsv[k];
		CHECK(others == 0 && bitsv[1] && bitsv[2] && bitsv[3], "exactly report IDs 1, 2 and 3");
	}
	check_collections();
	{
		uint8_t rr[REPORT_MAX];
		make_report(rr, 1, 0x1234, 0x5678);
		CHECK(rr[0] == 1 && (rr[1] & 1) && rr[2] == 0x34 && rr[3] == 0x12 && rr[4] == 0x78 && rr[5] == 0x56 &&
		      report_len(rr) == REPORT_LEN && report_btn(rr) == 1, "absolute report layout (ID 1, button, X, Y LE)");
		make_rel_report(rr, 0, -2, 300);
		CHECK(rr[0] == 2 && rr[1] == 0 && rr[2] == 0xfe && rr[3] == 0xff && rr[4] == 0x2c && rr[5] == 0x01 &&
		      report_len(rr) == 6 && rel_dx(rr) == -2 && rel_dy(rr) == 300, "relative report layout (ID 2, dx=-2 dy=300 LE signed)");
		CHECK(rel_clamp(40000) == 32767 && rel_clamp(-40000) == -32767 && rel_clamp(-5) == -5, "rel_clamp to +-32767");
	}

	/* negative tests: the checker must reject broken blobs */
	{
		uint8_t b[128];
		memcpy(b, d, dl); b[29] = 10;              /* HID bLength 10 */
		memset(&F, 0, sizeof F);
		CHECK(got_descs(b, dl) != 0, "negative: HID bLength 10 rejected");
		memcpy(b, d, dl); b[4] = 71;               /* wrong length */
		memset(&F, 0, sizeof F);
		CHECK(got_descs(b, dl) != 0, "negative: wrong header length rejected");
		memcpy(b, d, dl); b[65] = 0x82;            /* hs ep address differs */
		memset(&F, 0, sizeof F);
		CHECK(got_descs(b, dl) != 0, "negative: different HS endpoint address rejected");
	}
	/* scaling sanity: integer math, endpoints and clamping */
	{
		struct axis a = { 0, 1447 };
		CHECK(scale(0, a) == 0 && scale(1447, a) == 32767 && scale(-5, a) == 0 &&
		      scale(5000, a) == 32767 && scale(723, a) == 16372,
		      "scale(): 0->%d 1447->%d -5->%d 5000->%d 723->%d",
		      scale(0, a), scale(1447, a), scale(-5, a), scale(5000, a), scale(723, a));
	}
	printf(fails ? "\n%d CHECK(S) FAILED\n" : "\nALL CHECKS PASSED\n", fails);
	return fails ? 1 : 0;
}
