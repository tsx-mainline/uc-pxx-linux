/*
 * LD_PRELOAD shim for the fault test of uc-pxx-bootctl (faults.py). Host only, never on a unit.
 *
 * It lets a host build of uc-pxx-bootctl run its REAL device path (no --file): the fixed paths
 * /sys/class/block/, /sys/block/, /sys/kernel/debug, /dev/mmcblk0, /dev/mmcblk0p13, /dev/mmcblk0p14 and
 * /dev/kmsg are moved into $SHIM_ROOT, stat() reports the three /dev nodes as block devices 179:0/13/14,
 * and O_DIRECT is dropped on the moved files. Every open, readlink, read error, pread, pwrite and fsync is
 * written to $SHIM_ROOT/trace, so the test sees the order of the calls.
 *
 * Faults (environment):
 *   SHIM_FAIL_OPEN=SUBSTR[:N]      open() of a path that contains SUBSTR fails (EIO), the first N times (default always)
 *   SHIM_FAIL_READ=SUBSTR[:N]      read() of such a file fails (EIO)
 *   SHIM_FAIL_READLINK=SUBSTR[:N]  readlink() of such a path fails (ENOENT)
 *   SHIM_CHANGE_ON_WOPEN=FILE=TEXT when the disk is opened for writing, $SHIM_ROOT/FILE gets TEXT (a value that
 *                                  changes between the check and the write)
 *   SHIM_PWRITE=eio | torn:K | die:K | corrupt   the first pwrite of the disk: EIO; K bytes then EIO; K bytes
 *                                  then _exit(9) (a power cut in the middle of the sector on a medium that is not
 *                                  atomic); all 512 bytes with byte 9 flipped
 *   SHIM_FSYNC_EIO=1               fsync() of the disk fails (the data is written)
 *   SHIM_READBACK_EIO=N            after the first pwrite of the disk, the next N preads of it fail
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <unistd.h>

#define MAXFD 1024
static char fdpath[MAXFD][256];   /* the original path of each open fd (empty: not ours) */
static int wrote, readback_left = -1;

static const char *root(void)
{
	const char *r = getenv("SHIM_ROOT");

	return r ? r : "/nonexistent-shim-root";
}

static void trace(const char *fmt, ...)
{
	static int (*ropen)(const char *, int, ...);
	static ssize_t (*rwrite)(int, const void *, size_t);
	char buf[600], path[512];
	va_list ap;
	int fd, n;

	if (!ropen)
		ropen = dlsym(RTLD_NEXT, "open");
	if (!rwrite)
		rwrite = dlsym(RTLD_NEXT, "write");
	va_start(ap, fmt);
	n = vsnprintf(buf, sizeof(buf) - 1, fmt, ap);
	va_end(ap);
	if (n < 0)
		return;
	if (n > (int)sizeof(buf) - 2)
		n = sizeof(buf) - 2;
	buf[n++] = '\n';
	snprintf(path, sizeof(path), "%s/trace", root());
	fd = ropen(path, O_WRONLY | O_APPEND | O_CREAT, 0644);
	if (fd >= 0) {
		if (rwrite(fd, buf, n) < 0) { /* nothing to do */ }
		close(fd);
	}
}

/* the moved path of a fixed path, or NULL when the path is not one of ours */
static const char *map(const char *p, char *out, size_t n)
{
	static const struct { const char *from, *to; int prefix; } m[] = {
		{ "/sys/class/block/", "/sysclass/", 1 },
		{ "/sys/block/", "/sysblock/", 1 },
		{ "/sys/kernel/debug", "/debug", 1 },
		{ "/dev/mmcblk0p13", "/boot_a.img", 0 },
		{ "/dev/mmcblk0p14", "/boot_b.img", 0 },
		{ "/dev/mmcblk0", "/disk.img", 0 },
		{ "/dev/kmsg", "/kmsg", 0 },
	};

	for (size_t i = 0; i < sizeof(m) / sizeof(m[0]); i++) {
		size_t l = strlen(m[i].from);

		if (m[i].prefix ? !strncmp(p, m[i].from, l) : !strcmp(p, m[i].from)) {
			snprintf(out, n, "%s%s%s", root(), m[i].to, p + l);
			return out;
		}
	}
	return NULL;
}

/* fault spec "SUBSTR[:N]" in env var `name` against path p: 1 = fail now (and count it) */
static int fault(const char *name, const char *p)
{
	static int used[8];
	static const char *names[8];
	const char *v = getenv(name), *c;
	char sub[256];
	int slot = -1, limit = -1;

	if (!v || !*v)
		return 0;
	c = strrchr(v, ':');
	if (c && c[1] >= '0' && c[1] <= '9') {
		snprintf(sub, sizeof(sub), "%.*s", (int)(c - v), v);
		limit = atoi(c + 1);
	} else
		snprintf(sub, sizeof(sub), "%s", v);
	if (!strstr(p, sub))
		return 0;
	for (int i = 0; i < 8; i++)
		if (!names[i] || !strcmp(names[i], name)) {
			names[i] = name;
			slot = i;
			break;
		}
	if (slot < 0 || (limit >= 0 && used[slot] >= limit))
		return 0;
	used[slot]++;
	return 1;
}

static int is_disk(int fd)
{
	return fd >= 0 && fd < MAXFD && !strcmp(fdpath[fd], "/dev/mmcblk0");
}

static int do_open(const char *p, int flags, mode_t mode)
{
	static int (*ropen)(const char *, int, ...);
	char m[512];
	const char *mp = map(p, m, sizeof(m));
	int fd;

	if (!ropen)
		ropen = dlsym(RTLD_NEXT, "open");
	if (!mp)
		return ropen(p, flags, mode);
	trace("open %s %s", p, (flags & O_ACCMODE) == O_RDONLY ? "r" : "w");
	if (fault("SHIM_FAIL_OPEN", p)) {
		trace("  fault: open EIO");
		errno = EIO;
		return -1;
	}
	if (!strcmp(p, "/dev/mmcblk0") && (flags & O_ACCMODE) != O_RDONLY) {
		const char *c = getenv("SHIM_CHANGE_ON_WOPEN"), *eq;

		if (c && (eq = strchr(c, '='))) {
			char f[512];
			FILE *fp;

			snprintf(f, sizeof(f), "%s/%.*s", root(), (int)(eq - c), c);
			if ((fp = fopen(f, "w"))) {
				fputs(eq + 1, fp);
				fclose(fp);
			}
			trace("  change: %.*s now \"%s\"", (int)(eq - c), c, eq + 1);
		}
	}
	fd = ropen(mp, flags & ~O_DIRECT, mode);
	if (fd >= 0 && fd < MAXFD)
		snprintf(fdpath[fd], sizeof(fdpath[fd]), "%s", p);
	return fd;
}

int open(const char *p, int flags, ...)
{
	va_list ap;
	mode_t mode = 0;

	va_start(ap, flags);
	if (flags & (O_CREAT | O_TMPFILE))
		mode = va_arg(ap, mode_t);
	va_end(ap);
	return do_open(p, flags, mode);
}

int open64(const char *p, int flags, ...)
{
	va_list ap;
	mode_t mode = 0;

	va_start(ap, flags);
	if (flags & (O_CREAT | O_TMPFILE))
		mode = va_arg(ap, mode_t);
	va_end(ap);
	return do_open(p, flags, mode);
}

int __open_2(const char *p, int flags)
{
	return do_open(p, flags, 0);
}

int close(int fd)
{
	static int (*rclose)(int);

	if (!rclose)
		rclose = dlsym(RTLD_NEXT, "close");
	if (fd >= 0 && fd < MAXFD)
		fdpath[fd][0] = 0;
	return rclose(fd);
}

ssize_t read(int fd, void *b, size_t n)
{
	static ssize_t (*rread)(int, void *, size_t);

	if (!rread)
		rread = dlsym(RTLD_NEXT, "read");
	if (fd >= 0 && fd < MAXFD && fdpath[fd][0] && fault("SHIM_FAIL_READ", fdpath[fd])) {
		trace("  fault: read EIO %s", fdpath[fd]);
		errno = EIO;
		return -1;
	}
	return rread(fd, b, n);
}

ssize_t readlink(const char *p, char *b, size_t n)
{
	static ssize_t (*rreadlink)(const char *, char *, size_t);
	char m[512];
	const char *mp = map(p, m, sizeof(m));

	if (!rreadlink)
		rreadlink = dlsym(RTLD_NEXT, "readlink");
	if (!mp)
		return rreadlink(p, b, n);
	trace("readlink %s", p);
	if (fault("SHIM_FAIL_READLINK", p)) {
		trace("  fault: readlink ENOENT");
		errno = ENOENT;
		return -1;
	}
	return rreadlink(mp, b, n);
}

static int fake_stat(const char *p, struct stat *st)
{
	static int (*rstat)(const char *, struct stat *);
	char m[512];
	const char *mp = map(p, m, sizeof(m));
	int r;

	if (!rstat)
		rstat = dlsym(RTLD_NEXT, "stat");
	if (!mp)
		return rstat(p, st);
	r = rstat(mp, st);
	if (r == 0 && !strncmp(p, "/dev/mmcblk0", 12)) {
		st->st_mode = S_IFBLK | 0660;
		st->st_rdev = makedev(179, !strcmp(p, "/dev/mmcblk0p13") ? 13 : !strcmp(p, "/dev/mmcblk0p14") ? 14 : 0);
	}
	return r;
}

int stat(const char *p, struct stat *st)
{
	return fake_stat(p, st);
}

int stat64(const char *p, struct stat64 *st)
{
	return fake_stat(p, (struct stat *)st);   /* the same layout on x86-64 */
}

ssize_t pread(int fd, void *b, size_t n, off_t off)
{
	static ssize_t (*rpread)(int, void *, size_t, off_t);

	if (!rpread)
		rpread = dlsym(RTLD_NEXT, "pread");
	if (is_disk(fd)) {
		trace("pread disk %zu@%lld", n, (long long)off);
		if (wrote && readback_left != 0) {
			if (readback_left < 0) {
				const char *v = getenv("SHIM_READBACK_EIO");

				readback_left = v ? atoi(v) : 0;
			}
			if (readback_left > 0) {
				readback_left--;
				trace("  fault: pread EIO");
				errno = EIO;
				return -1;
			}
		}
	}
	return rpread(fd, b, n, off);
}

ssize_t pread64(int fd, void *b, size_t n, off64_t off)
{
	return pread(fd, b, n, off);
}

ssize_t pwrite(int fd, const void *b, size_t n, off_t off)
{
	static ssize_t (*rpwrite)(int, const void *, size_t, off_t);
	const char *mode = getenv("SHIM_PWRITE");

	if (!rpwrite)
		rpwrite = dlsym(RTLD_NEXT, "pwrite");
	if (!is_disk(fd))
		return rpwrite(fd, b, n, off);
	trace("pwrite disk %zu@%lld", n, (long long)off);
	if (!wrote++ && mode && *mode) {
		if (!strcmp(mode, "eio")) {
			trace("  fault: pwrite EIO");
			errno = EIO;
			return -1;
		}
		if (!strncmp(mode, "torn:", 5) || !strncmp(mode, "die:", 4)) {
			size_t k = (size_t)atoi(strchr(mode, ':') + 1);

			if (k > n)
				k = n;
			if (k && rpwrite(fd, b, k, off) < 0)
				return -1;
			fsync(fd);
			if (mode[0] == 'd') {
				trace("  fault: died after %zu bytes", k);
				_exit(9);
			}
			trace("  fault: torn after %zu bytes, EIO", k);
			errno = EIO;
			return -1;
		}
		if (!strcmp(mode, "corrupt")) {
			unsigned char c[512];

			memcpy(c, b, n < 512 ? n : 512);
			c[9] ^= 0xff;
			trace("  fault: corrupt write");
			return rpwrite(fd, c, n, off) < 0 ? -1 : (ssize_t)n;
		}
	}
	return rpwrite(fd, b, n, off);
}

ssize_t pwrite64(int fd, const void *b, size_t n, off64_t off)
{
	return pwrite(fd, b, n, off);
}

int fsync(int fd)
{
	static int (*rfsync)(int);

	if (!rfsync)
		rfsync = dlsym(RTLD_NEXT, "fsync");
	if (is_disk(fd)) {
		trace("fsync disk");
		if (getenv("SHIM_FSYNC_EIO")) {
			rfsync(fd);
			trace("  fault: fsync EIO");
			errno = EIO;
			return -1;
		}
	}
	return rfsync(fd);
}
