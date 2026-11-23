/*
 * uc-pxx-bootctl — minimal, defensive AvbABData helper for the UC-P10 mainline image.
 *
 * mark-successful: what Android's boot_control markBootSuccessful() / libavb avb_ab_mark_slot_successful()
 *   does — on a healthy boot set the booted slot to successful (tries_remaining=0, successful_boot=1),
 *   priority untouched. Refuses unless the booted slot is the expected one AND currently bootable, and
 *   (with --token) unless the boot partition of the expected slot (boot_a for --expect a, boot_b for
 *   --expect b) holds the very image that is running (so a `fastboot boot` RAM boot can never bless
 *   whatever happens to be in that boot partition).
 * arm-trying: re-arm slot A to "trying" {15,7,0} before flashing boot_a, so a bad new image runs down
 *   its tries and U-Boot falls back to slot B. Requires slot B successful (priority 1..14) and leaves it
 *   byte-identical.
 * Neither command modifies the bytes of the other slot (mark: the slot that is not marked; arm: slot B).
 *
 * The eMMC reliable-write precondition (owner 2026-11-20; RULES.md, the cardinal rule: an A/B write is a
 * reliable write only with both FUA and the write-back cache, and the card's reliable write on). Before a
 * write of the real eMMC, as the last check before the device is opened for writing (also for --dry-run):
 *   /sys/block/mmcblk0/queue/fua = "1", /sys/block/mmcblk0/queue/write_cache = "write back", and in the
 *   card's EXT_CSD (/sys/kernel/debug/<host>/<card>/ext_csd, the card named by /sys/block/mmcblk0/device;
 *   1024 hex digits and a newline) byte 166 bit 2 (EN_REL_WR) set, byte 167 (WR_REL_SET) = 0x1f, byte 222
 *   (REL_WR_SEC_C) = 1. The rule of uc-pxx-arm-slot 818e5d1b. The tool never mounts debugfs (OpenRC's sysfs
 *   service mounts it at boot; the shell callers mount it when it is not).
 *   When it does not hold (also: a value that cannot be read, three tries 100 ms apart):
 *   - arm-trying refuses (exit 1, nothing written; A and B stay as they are, B successful).
 *   - mark-successful refuses (exit 1, nothing written) when the other slot is a successful fallback
 *     (priority > 0, successful): the slot stays trying, its tries run down and U-Boot starts the other slot.
 *     When the other slot is NOT a successful fallback (both trying after a libavb reset, or the other slot
 *     disabled), a refused mark would run this slot's tries down with no proven slot left (zero bootable
 *     slots once the other slot's tries are gone too): then it marks as before and logs the warning.
 *
 *
 * AvbABData = first 32 bytes of eMMC LBA 49156 (misc partition start 49152 + 4):
 *   0..3 magic "\0AB0" | 4 version_major (1) | 5 version_minor | 6..7 reserved
 *   8..11 slot A {priority, tries_remaining, successful_boot, reserved}
 *   12..15 slot B {same}
 *   16..27 reserved | 28..31 crc32(bytes 0..27), stored BIG-endian
 * Bytes 32..511 of the sector are U-Boot leftovers and are written back unchanged.
 *
 * Usage:
 *   uc-pxx-bootctl status            [--file PATH]
 *   uc-pxx-bootctl mark-successful   --expect a|b [--token TOKEN] [--dry-run] [--file PATH]
 *   uc-pxx-bootctl arm-trying        --slot a [--dry-run] [--file PATH]
 * --file operates on a 512-byte sector image instead of the eMMC (testing; skips device checks;
 *   --token is then compared against the file given by --boot-file (the stand-in for the boot
 *   partition of the expected slot), default none = refuse).
 * --sysfs-root DIR (testing, only with --file): run the reliable-write check against DIR/sys/block/mmcblk0
 *   and DIR/sys/kernel/debug instead of /sys (without it, --file skips the check as it skips the device
 *   checks). --boot-file and --sysfs-root without --file are refused (exit 1, nothing read or written).
 * Exit: 0 = done / nothing to do
 *       1 = refused, on-disk state unchanged
 *       2 = I/O error, but the on-disk sector was verified to be the original (unchanged or restored)
 *       3 = ON-DISK STATE UNKNOWN — do not reboot, inspect LBA 49156 by hand
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <unistd.h>

#define EMMC_DEV     "/dev/mmcblk0"
#define EMMC_SYSFS   "/sys/class/block/mmcblk0"
#define MISC_SYSFS   EMMC_SYSFS "/mmcblk0p5"
#define BOOTA_SYSFS  EMMC_SYSFS "/mmcblk0p13"
#define BOOTA_DEV    "/dev/mmcblk0p13"
#define BOOTB_SYSFS  EMMC_SYSFS "/mmcblk0p14"
#define BOOTB_DEV    "/dev/mmcblk0p14"
#define MISC_START   49152ULL
#define AB_LBA       49156ULL
#define SECTOR       512
#define TOKEN_OFF    48          /* Android boot image header v0: name[16] at offset 48 */
#define TOKEN_LEN    16
/* the reliable-write precondition (paths below sys_root in tests) */
#define RW_FUA       "/sys/block/mmcblk0/queue/fua"
#define RW_WCACHE    "/sys/block/mmcblk0/queue/write_cache"
#define RW_CARD      "/sys/block/mmcblk0/device"
#define RW_DEBUGFS   "/sys/kernel/debug"
#define EXT_CSD_LEN  512         /* bytes; the debugfs file has 2 hex digits each and a newline */

enum { RC_OK = 0, RC_REFUSED = 1, RC_IO_UNCHANGED = 2, RC_UNKNOWN = 3 };

static const char *file_path;  /* NULL = real eMMC */
static const char *boot_file;  /* test stand-in for the boot partition of the expected slot when --file is used */
static const char *sys_root;   /* test only, with --file: stands for "/" in the paths of the reliable-write check */

static void logmsg(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void logmsg(const char *fmt, ...)
{
	char buf[512];
	va_list ap;
	int fd;

	va_start(ap, fmt);
	vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	fprintf(stderr, "uc-pxx-bootctl: %s\n", buf);
	if (!file_path && (fd = open("/dev/kmsg", O_WRONLY)) >= 0) {
		dprintf(fd, "uc-pxx-bootctl: %s\n", buf);
		close(fd);
	}
}

static uint32_t crc32_ieee(const uint8_t *p, size_t n)
{
	uint32_t c = 0xffffffffu;

	for (size_t i = 0; i < n; i++) {
		c ^= p[i];
		for (int k = 0; k < 8; k++)
			c = (c >> 1) ^ (0xedb88320u & (0u - (c & 1u)));
	}
	return ~c;
}

static uint32_t be32(const uint8_t *p)
{
	return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

static void put_be32(uint8_t *p, uint32_t v)
{
	p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v;
}

/* slot states libavb can hold: successful, trying, or unbootable (tries 0, not successful) */
static int slot_legal(const uint8_t *s)
{
	if (s[0] > 15 || s[1] > 7 || s[3] != 0)
		return 0;
	if (s[2] == 1)
		return s[1] == 0;          /* successful must have tries 0 (succ=1,tries>0 bricked a unit) */
	return s[2] == 0;              /* trying (tries>0) or unbootable (tries 0) */
}

/* libavb slot_is_bootable() */
static int slot_bootable(const uint8_t *s)
{
	return s[0] > 0 && (s[2] == 1 || s[1] > 0);
}

/* Full validation of a 32-byte AvbABData block. Returns NULL if OK, else a reason. */
static const char *validate(const uint8_t *ab)
{
	static const uint8_t magic[4] = { 0x00, 'A', 'B', '0' };

	if (memcmp(ab, magic, 4))
		return "bad magic";
	if (ab[4] != 1)
		return "unsupported version_major";
	if (ab[6] || ab[7])
		return "reserved bytes 6..7 not zero";
	for (int i = 16; i < 28; i++)
		if (ab[i])
			return "reserved bytes 16..27 not zero";
	if (be32(ab + 28) != crc32_ieee(ab, 28))
		return "crc32 mismatch (big-endian)";
	if (!slot_legal(ab + 8))
		return "slot A in illegal state";
	if (!slot_legal(ab + 12))
		return "slot B in illegal state";
	if (!slot_bootable(ab + 8) && !slot_bootable(ab + 12))
		return "no bootable slot";
	return NULL;
}

/* libavb avb_ab_flow slot choice: highest priority among BOOTABLE slots, slot A on a tie; -1 if none */
static int libavb_pick(const uint8_t *ab)
{
	int a = slot_bootable(ab + 8), b = slot_bootable(ab + 12);

	if (a && b)
		return ab[12] > ab[8] ? 1 : 0;
	return a ? 0 : b ? 1 : -1;
}

static int read_text(const char *path, char *out, size_t n)
{
	int fd = open(path, O_RDONLY);
	ssize_t r;

	if (fd < 0)
		return -1;
	r = read(fd, out, n - 1);
	close(fd);
	if (r < 0)
		return -1;
	out[r] = 0;
	return 0;
}

/* /dev/<node> must be the block device sysfs describes (major:minor) */
static int same_dev(const char *node, const char *sysfs_dir)
{
	char buf[64], path[256];
	unsigned maj, min;
	struct stat st;

	snprintf(path, sizeof(path), "%s/dev", sysfs_dir);
	if (read_text(path, buf, sizeof(buf)) || sscanf(buf, "%u:%u", &maj, &min) != 2)
		return 0;
	if (stat(node, &st) || !S_ISBLK(st.st_mode))
		return 0;
	return major(st.st_rdev) == maj && minor(st.st_rdev) == min;
}

/* /dev/mmcblk0 must be the eMMC whose p5 is "misc" at 49152 (and, when need_boot is 0 or 1, p13
   "boot_a" or p14 "boot_b": the boot partition of the slot to mark) */
static const char *check_device(int need_boot)
{
	char buf[256];

	if (read_text(EMMC_SYSFS "/device/type", buf, sizeof(buf)) || strncmp(buf, "MMC", 3))
		return "mmcblk0 is not an eMMC";
	if (read_text(EMMC_SYSFS "/queue/logical_block_size", buf, sizeof(buf)) || atoi(buf) != SECTOR)
		return "eMMC logical block size is not 512";
	if (read_text(MISC_SYSFS "/uevent", buf, sizeof(buf)) || !strstr(buf, "PARTNAME=misc\n"))
		return "mmcblk0p5 is not 'misc'";
	if (read_text(MISC_SYSFS "/start", buf, sizeof(buf)) || strtoull(buf, NULL, 10) != MISC_START)
		return "misc does not start at 49152";
	if (!same_dev(EMMC_DEV, EMMC_SYSFS))
		return EMMC_DEV " is not the device sysfs calls mmcblk0";
	if (need_boot == 0) {
		if (read_text(BOOTA_SYSFS "/uevent", buf, sizeof(buf)) || !strstr(buf, "PARTNAME=boot_a\n"))
			return "mmcblk0p13 is not 'boot_a'";
		if (!same_dev(BOOTA_DEV, BOOTA_SYSFS))
			return BOOTA_DEV " is not the device sysfs calls mmcblk0p13";
	}
	if (need_boot == 1) {
		if (read_text(BOOTB_SYSFS "/uevent", buf, sizeof(buf)) || !strstr(buf, "PARTNAME=boot_b\n"))
			return "mmcblk0p14 is not 'boot_b'";
		if (!same_dev(BOOTB_DEV, BOOTB_SYSFS))
			return BOOTB_DEV " is not the device sysfs calls mmcblk0p14";
	}
	return NULL;
}

/* the whole of a small file into out (NUL-terminated); its length, or -1. A file of n - 1 bytes or more
   reads as n - 1 bytes (the callers check the exact length). */
static ssize_t read_file(const char *path, char *out, size_t n)
{
	int fd = open(path, O_RDONLY);
	size_t len = 0;

	if (fd < 0)
		return -1;
	while (len < n - 1) {
		ssize_t r = read(fd, out + len, n - 1 - len);

		if (r < 0 && errno == EINTR)
			continue;
		if (r < 0) {
			close(fd);
			return -1;
		}
		if (r == 0)
			break;
		len += (size_t)r;
	}
	close(fd);
	out[len] = 0;
	return (ssize_t)len;
}

/* sys_root + path into out; 0, or -1 when it does not fit */
static int rw_path(char *out, size_t n, const char *path)
{
	int r = snprintf(out, n, "%s%s", sys_root ? sys_root : "", path);

	return r < 0 || (size_t)r >= n ? -1 : 0;
}

/* a sysfs value with its one trailing newline removed; 0, or -1 when it cannot be read */
static int read_value(const char *path, char *out, size_t n)
{
	char p[512];
	ssize_t len;

	if (rw_path(p, sizeof(p), path) || (len = read_file(p, out, n)) < 0)
		return -1;
	if (len > 0 && out[len - 1] == '\n')
		out[len - 1] = 0;
	return 0;
}

static int hexval(char c)
{
	return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1;
}

/* the kernel's card name (mmc_card_id): "mmc" + host number + ":" + the RCA in hex, nothing else */
static int card_name_ok(const char *s)
{
	const char *p = s + 3;

	if (strncmp(s, "mmc", 3) || *p < '0' || *p > '9')
		return 0;
	while (*p >= '0' && *p <= '9')
		p++;
	if (*p++ != ':' || !*p)
		return 0;
	for (; *p; p++)
		if (hexval(*p) < 0)
			return 0;
	return 1;
}

static char rw_why[200];

/* one read of the reliable-write precondition; NULL when it holds, else the reason */
static const char *relwrite_once(void)
{
	char val[64], p[512], link[256], xcsd[EXT_CSD_LEN * 2 + 64];
	const char *card, *colon;
	unsigned b166, b167, b222;
	ssize_t n;
	int r;

	if (read_value(RW_FUA, val, sizeof(val)))
		return "queue/fua of mmcblk0 cannot be read";
	if (strcmp(val, "1")) {
		snprintf(rw_why, sizeof(rw_why), "queue/fua of mmcblk0 is \"%.16s\", not 1", val);
		return rw_why;
	}
	if (read_value(RW_WCACHE, val, sizeof(val)))
		return "queue/write_cache of mmcblk0 cannot be read";
	if (strcmp(val, "write back")) {
		snprintf(rw_why, sizeof(rw_why), "queue/write_cache of mmcblk0 is \"%.16s\", not \"write back\"", val);
		return rw_why;
	}
	if (rw_path(p, sizeof(p), RW_CARD) || (n = readlink(p, link, sizeof(link) - 1)) <= 0 ||
	    (size_t)n >= sizeof(link) - 1)
		return "the card of mmcblk0 cannot be named (no device link)";
	link[n] = 0;
	card = strrchr(link, '/');
	card = card ? card + 1 : link;
	if (!card_name_ok(card))
		return "the card of mmcblk0 cannot be named (not mmcN:RCA)";
	colon = strchr(card, ':');
	r = snprintf(p, sizeof(p), "%s%s/%.*s/%s/ext_csd", sys_root ? sys_root : "", RW_DEBUGFS,
		     (int)(colon - card), card, card);
	if (r < 0 || (size_t)r >= sizeof(p))
		return "the EXT_CSD path is too long";
	n = read_file(p, xcsd, sizeof(xcsd));
	if (n != EXT_CSD_LEN * 2 + 1 || xcsd[EXT_CSD_LEN * 2] != '\n')
		return "EXT_CSD of the card cannot be read (no debugfs, or not 1024 hex digits and a newline)";
	for (int i = 0; i < EXT_CSD_LEN * 2; i++)
		if (hexval(xcsd[i]) < 0)
			return "EXT_CSD of the card is not hex";
	b166 = (unsigned)(hexval(xcsd[332]) << 4 | hexval(xcsd[333]));
	b167 = (unsigned)(hexval(xcsd[334]) << 4 | hexval(xcsd[335]));
	b222 = (unsigned)(hexval(xcsd[444]) << 4 | hexval(xcsd[445]));
	if (!(b166 & 0x04)) {
		snprintf(rw_why, sizeof(rw_why), "EXT_CSD EN_REL_WR is off (WR_REL_PARAM 0x%02x)", b166);
		return rw_why;
	}
	if (b167 != 0x1f) {
		snprintf(rw_why, sizeof(rw_why), "EXT_CSD WR_REL_SET is 0x%02x, not 0x1f", b167);
		return rw_why;
	}
	if (b222 != 0x01) {
		snprintf(rw_why, sizeof(rw_why), "EXT_CSD REL_WR_SEC_C is 0x%02x, not 0x01", b222);
		return rw_why;
	}
	return NULL;
}

/* the reliable-write precondition, three tries 100 ms apart; NULL when it holds, else the last reason */
static const char *relwrite_check(void)
{
	const struct timespec ts = { 0, 100 * 1000 * 1000 };
	const char *why = NULL;

	for (int i = 0; i < 3; i++) {
		if (!(why = relwrite_once()))
			return NULL;
		if (i < 2)
			nanosleep(&ts, NULL);
	}
	return why;
}

static void *aligned_sector(void)
{
	void *buf;

	if (posix_memalign(&buf, 4096, 4096))
		return NULL;
	memset(buf, 0, 4096);
	return buf;
}

/* one O_DIRECT 512-byte read of the AB sector */
static int read_sector(uint8_t *out)
{
	const char *path = file_path ? file_path : EMMC_DEV;
	off_t off = file_path ? 0 : (off_t)(AB_LBA * SECTOR);
	void *buf = aligned_sector();
	int fd, ok;

	if (!buf)
		return -1;
	fd = open(path, O_RDONLY | (file_path ? 0 : O_DIRECT));
	if (fd < 0) {
		free(buf);
		return -1;
	}
	ok = pread(fd, buf, SECTOR, off) == SECTOR;
	close(fd);
	if (ok)
		memcpy(out, buf, SECTOR);
	free(buf);
	return ok ? 0 : -1;
}

/* read with retries; returns 0 and fills out on success */
static int read_sector_retry(uint8_t *out)
{
	const struct timespec ts = { 0, 100 * 1000 * 1000 };

	for (int i = 0; i < 5; i++) {
		if (!read_sector(out))
			return 0;
		nanosleep(&ts, NULL);
	}
	return -1;
}

/* one 512-byte O_DIRECT|O_DSYNC (FUA) write of exactly the AB sector, then fsync */
static int write_sector(const uint8_t *in)
{
	const char *path = file_path ? file_path : EMMC_DEV;
	off_t off = file_path ? 0 : (off_t)(AB_LBA * SECTOR);
	void *buf = aligned_sector();
	int fd, ok;

	if (!buf)
		return -1;
	memcpy(buf, in, SECTOR);
	fd = open(path, O_WRONLY | O_DSYNC | (file_path ? 0 : O_DIRECT));
	if (fd < 0) {
		free(buf);
		return -1;
	}
	ok = pwrite(fd, buf, SECTOR, off) == SECTOR;
	ok = (fsync(fd) == 0) && ok;
	close(fd);
	free(buf);
	return ok ? 0 : -1;
}

/*
 * Write `next` over `cur` and prove the result by read-back, whatever the write call returned.
 * Returns RC_OK (next on disk), RC_IO_UNCHANGED (cur on disk, unchanged or restored) or RC_UNKNOWN.
 */
static int commit(const uint8_t *cur, const uint8_t *next)
{
	uint8_t back[SECTOR];
	int wr = write_sector(next);

	if (wr)
		logmsg("write call failed: %s; checking what is on disk", strerror(errno));
	if (!read_sector_retry(back)) {
		if (!memcmp(back, next, SECTOR))
			return RC_OK;   /* the new sector is on disk and verified, whatever the write call said */
		if (!memcmp(back, cur, SECTOR)) {
			logmsg("write did not take; original sector still on disk (unchanged)");
			return RC_IO_UNCHANGED;
		}
	}
	logmsg("on-disk sector is neither old nor new (or unreadable); restoring the original");
	for (int i = 0; i < 3; i++) {
		write_sector(cur);
		if (!read_sector_retry(back) && !memcmp(back, cur, SECTOR)) {
			logmsg("original sector restored and verified");
			return RC_IO_UNCHANGED;
		}
	}
	logmsg("!!! ON-DISK A/B STATE UNKNOWN — DO NOT REBOOT — inspect LBA %llu by hand !!!", AB_LBA);
	return RC_UNKNOWN;
}

/* the running image's token must equal the name field of the header of boot_a (slot 0) or boot_b (slot 1) */
static int token_matches(const char *token, int slot)
{
	const char *dev = slot == 0 ? BOOTA_DEV : slot == 1 ? BOOTB_DEV : NULL;
	const char *path = boot_file ? boot_file : (file_path ? NULL : dev);
	char want[TOKEN_LEN + 1] = { 0 }, have[TOKEN_LEN + 1] = { 0 };
	uint8_t hdr[64];
	int fd, ok;

	if (!path || strlen(token) == 0 || strlen(token) > TOKEN_LEN - 1)
		return 0;
	strncpy(want, token, TOKEN_LEN);
	fd = open(path, O_RDONLY);
	if (fd < 0)
		return 0;
	ok = pread(fd, hdr, sizeof(hdr), 0) == sizeof(hdr);
	close(fd);
	if (!ok || memcmp(hdr, "ANDROID!", 8))
		return 0;
	memcpy(have, hdr + TOKEN_OFF, TOKEN_LEN);
	have[TOKEN_LEN] = 0;
	return !strcmp(want, have);
}

static void describe(const char *tag, const uint8_t *ab)
{
	logmsg("%s: A{prio %u tries %u succ %u} B{prio %u tries %u succ %u} crc %08x",
	       tag, ab[8], ab[9], ab[10], ab[12], ab[13], ab[14], be32(ab + 28));
}

/* common post-checks: result validates and only the allowed bytes of the target slot changed */
static int only_target_changed(const uint8_t *cur, const uint8_t *next, int slot, int allow_prio)
{
	int base = 8 + 4 * slot;

	if (memcmp(next + 8 + 4 * !slot, cur + 8 + 4 * !slot, 4))
		return 0;
	for (int i = 0; i < SECTOR; i++) {
		int allowed = (i >= base + (allow_prio ? 0 : 1) && i <= base + 2) || (i >= 28 && i <= 31);

		if (next[i] != cur[i] && !allowed)
			return 0;
	}
	return 1;
}

static int usage(void)
{
	fprintf(stderr, "usage: uc-pxx-bootctl status | mark-successful --expect a|b [--token T] | "
		"arm-trying --slot a   [--dry-run] [--file PATH [--boot-file PATH] [--sysfs-root DIR]]\n");
	return RC_REFUSED;
}

int main(int argc, char **argv)
{
	const char *cmd = argc > 1 ? argv[1] : "", *token = NULL, *why;
	int expect = -1, arm_slot = -1, dry = 0, picked, mark, arm;
	uint8_t cur[SECTOR], next[SECTOR];

	for (int i = 2; i < argc; i++) {
		if (!strcmp(argv[i], "--dry-run"))
			dry = 1;
		else if (!strcmp(argv[i], "--file") && i + 1 < argc)
			file_path = argv[++i];
		else if (!strcmp(argv[i], "--boot-file") && i + 1 < argc)
			boot_file = argv[++i];
		else if (!strcmp(argv[i], "--sysfs-root") && i + 1 < argc)
			sys_root = argv[++i];
		else if (!strcmp(argv[i], "--token") && i + 1 < argc)
			token = argv[++i];
		else if (!strcmp(argv[i], "--expect") && i + 1 < argc) {
			i++;
			expect = !strcmp(argv[i], "a") ? 0 : !strcmp(argv[i], "b") ? 1 : -1;
		} else if (!strcmp(argv[i], "--slot") && i + 1 < argc) {
			i++;
			arm_slot = !strcmp(argv[i], "a") ? 0 : -1;
		} else
			return usage();
	}
	mark = !strcmp(cmd, "mark-successful");
	arm = !strcmp(cmd, "arm-trying");
	if (!mark && !arm && strcmp(cmd, "status"))
		return usage();
	/* the test stand-ins never act on the real eMMC (BOOTCTL-11c2afcd review N-2) */
	if (!file_path && (boot_file || sys_root)) {
		fprintf(stderr, "uc-pxx-bootctl: refusing: --boot-file and --sysfs-root are for tests, only with --file\n");
		return RC_REFUSED;
	}

	if (!file_path && (why = check_device(mark && token ? expect : -1))) {
		logmsg("refusing: %s", why);
		return RC_REFUSED;
	}
	if (read_sector_retry(cur)) {
		logmsg("read of LBA %llu failed: %s", AB_LBA, strerror(errno));
		return RC_REFUSED;
	}
	if ((why = validate(cur))) {
		logmsg("refusing: current AvbABData invalid: %s", why);
		return RC_REFUSED;
	}
	picked = libavb_pick(cur);
	describe("current", cur);

	if (!mark && !arm) {
		printf("libavb-would-boot: %c\n", picked < 0 ? '-' : "ab"[picked]);
		return RC_OK;
	}

	memcpy(next, cur, SECTOR);
	if (mark) {
		uint8_t *s = cur + 8 + 4 * expect;

		if (expect < 0) {
			logmsg("refusing: --expect a|b is required");
			return RC_REFUSED;
		}
		if (picked != expect) {
			logmsg("refusing: libavb would boot slot %c, expected %c",
			       picked < 0 ? '-' : "ab"[picked], "ab"[expect]);
			return RC_REFUSED;
		}
		if (!slot_bootable(s)) {
			logmsg("refusing: slot %c is not bootable", "ab"[expect]);
			return RC_REFUSED;
		}
		if (s[2] == 1) {
			logmsg("slot %c already successful, nothing to do", "ab"[expect]);
			return RC_OK;
		}
		if (token && !token_matches(token, expect)) {
			logmsg("refusing: boot_%c does not hold the running image (token %s); RAM boot?", "ab"[expect], token);
			return RC_REFUSED;
		}
		if (!token) {
			logmsg("refusing: --token is required to mark a slot successful");
			return RC_REFUSED;
		}
		next[8 + 4 * expect + 1] = 0;  /* tries_remaining */
		next[8 + 4 * expect + 2] = 1;  /* successful_boot */
	} else {
		const uint8_t *b = cur + 12;

		if (arm_slot != 0) {
			logmsg("refusing: only --slot a is supported");
			return RC_REFUSED;
		}
		if (!(b[2] == 1 && b[1] == 0 && b[0] >= 1 && b[0] <= 14)) {
			logmsg("refusing: slot B must be successful with priority 1..14 to stay the fallback");
			return RC_REFUSED;
		}
		if (cur[8] == 15 && cur[9] == 7 && cur[10] == 0) {
			logmsg("slot a already armed trying {15,7,0}, nothing to do");
			return RC_OK;
		}
		next[8] = 15;  /* priority above B so A is tried first */
		next[9] = 7;   /* tries_remaining */
		next[10] = 0;  /* successful_boot */
	}
	put_be32(next + 28, crc32_ieee(next, 28));

	/* belt and braces before touching the disk */
	if ((why = validate(next))) {
		logmsg("internal error, new state invalid: %s", why);
		return RC_REFUSED;
	}
	if (!only_target_changed(cur, next, mark ? expect : 0, arm)) {
		logmsg("internal error, a byte outside the target slot/crc would change");
		return RC_REFUSED;
	}
	if (!slot_bootable(next + 12) && !(mark && expect == 0 && slot_bootable(next + 8))) {
		logmsg("internal error, the new state fails the bootable-slot check");
		return RC_REFUSED;
	}
	/*
	 * The eMMC reliable-write precondition, on the real eMMC (with --file only when --sysfs-root names a
	 * test folder). It is the last check, right before the device is opened for the write (the callers
	 * hold /run/uc-pxx-abdata.lock), and it runs for --dry-run too. arm-trying: always refused when it
	 * fails (B is successful, checked above). mark-successful: refused when the other slot is a
	 * successful fallback; else marked as before, with the warning (see the header).
	 */
	if ((!file_path || sys_root) && (why = relwrite_check())) {
		int other = mark ? !expect : 1;
		const uint8_t *o = cur + 8 + 4 * other;

		if (arm || (o[0] > 0 && o[2] == 1)) {
			if (arm)
				logmsg("refusing: eMMC reliable write not confirmed: %s; nothing written", why);
			else
				logmsg("refusing: eMMC reliable write not confirmed: %s; nothing written: slot %c stays "
				       "trying, and U-Boot starts slot %c (successful) when its tries are used up",
				       why, "ab"[expect], "ab"[other]);
			return RC_REFUSED;
		}
		logmsg("WARNING: eMMC reliable write not confirmed: %s; slot %c is not a successful fallback "
		       "{prio %u tries %u succ %u}, so slot %c is marked anyway (a refused mark would use up its tries "
		       "with no proven slot left)", why, "ab"[other], o[0], o[1], o[2], "ab"[expect]);
	}
	describe(dry ? "would write" : "writing", next);
	if (dry)
		return RC_OK;

	switch (commit(cur, next)) {
	case RC_OK:
		logmsg(mark ? "slot %c marked successful (verified by read-back)"
			    : "slot %c armed trying {15,7,0} (verified by read-back)", "ab"[mark ? expect : 0]);
		return RC_OK;
	case RC_IO_UNCHANGED:
		return RC_IO_UNCHANGED;
	default:
		return RC_UNKNOWN;
	}
}
