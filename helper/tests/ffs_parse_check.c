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
 * IDs 1 and 2 only, each report's input bits == its length minus the ID
 * byte, round 8).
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
	{
		unsigned k, others = 0;
		for (k = 3; k < 256; k++) others += bitsv[k];
		CHECK(others == 0 && bitsv[1] && bitsv[2], "exactly report IDs 1 and 2");
	}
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
