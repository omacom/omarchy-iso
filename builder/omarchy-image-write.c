/*
 * omarchy-image-write: put the root image on the install target at the speed
 * of the drive.
 *
 *   omarchy-image-write write-squashfs IMAGE.sfs TARGET [THREADS]
 *   omarchy-image-write seal IMAGE.sfs [--skip-map BITMAP]
 *
 * One thread that decodes, copies and writes in turn (zstdcat | dd) gives the
 * drive one request at a time, and it sits idle while zstd works. The ISO's
 * omarchy-root.sfs is a squashfs holding one file, the raw root image.
 * squashfs compresses every block of a file on its own and lists their sizes
 * in the file's inode, so from that list alone the target offset of every
 * block is known before anything is decoded. N threads each take the next
 * block, decode it with libzstd into their own buffer and pwrite() it with
 * O_DIRECT, without mounting the squashfs. Read through a mount instead, the
 * kernel decodes the same blocks behind one loop device and takes 1.7 s for
 * this image where libzstd takes 1.0 s (i5-12600K, page cache warm), and the
 * page cache it fills is the decoded file's, so the order below could not tell
 * what the verify left cached. The squashfs must hold one regular file,
 * compressed with zstd, without a fragment (mksquashfs -no-fragments).
 *
 * seal, which the ISO build runs, appends the XXH64 of every block to the
 * image, and write-squashfs checks each block against it before writing. The
 * boot verifies the whole image, but a machine whose RAM cannot hold it reads
 * some of it off the stick again for the write, and squashfs blocks have no
 * checksum of their own. The table is covered by the image's BLAKE3 checksum, and the
 * kernel mounts the image as before: it reads no further than the superblock
 * says.
 *
 * Without a skip map (OBLKSUM1), blocks that are all zeros are left unwritten,
 * as dd conv=sparse does. With --skip-map (OBLKSUM2), the trailer carries a
 * bit-packed map of unallocated frames (plus its XXH64); write-squashfs skips
 * only frames marked in that map and writes every other frame, including
 * allocated all-zero frames, so a dirty LUKS target keeps valid data checksums.
 *
 * Exit status: 0 sealed, or written and synced; 2 the image is not one this
 * tool writes (a squashfs of another shape, or bad arguments), nothing written,
 * so the caller can write it another way; 1 failed: the target could not be
 * used (missing, in use, too small) or the write failed partway.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fs.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#define XXH_INLINE_ALL
#include <xxhash.h>
#include <zstd.h>

#define MAX_FRAME	(16 << 20)	/* largest block accepted */
#define ALIGN		4096		/* O_DIRECT: sizes and offsets */
#define MAX_THREADS	64
#define MAX_BATCH	16		/* max consecutive frames per worker grab */
#define DROP_WINDOW	(16 << 20)	/* drop uncached source pages after this many bytes */

/* squashfs 4.0, as in the kernel's fs/squashfs/squashfs_fs.h. */
#define SQUASHFS_MAGIC		0x73717368u
#define SQUASHFS_ZSTD		6
#define SQUASHFS_SUPER		96
#define SQUASHFS_METADATA	8192
#define SQUASHFS_META_STORED	(1 << 15)	/* metadata block not compressed */
#define SQUASHFS_BLOCK_STORED	(1 << 24)	/* data block not compressed */
#define SQUASHFS_INVALID_FRAG	0xffffffffu
#define SQUASHFS_REG_TYPE	2
#define SQUASHFS_LREG_TYPE	9

/* The end of a sealed image: zeros up to a whole sector, an optional skip
 * bitmap and its XXH64 (OBLKSUM2), the blocks' XXH64 values, and the magic,
 * all little-endian. */
#define SUMS_MAGIC	0x314d55534b4c424fu	/* "OBLKSUM1" */
#define SUMS_MAGIC2	0x324d55534b4c424fu	/* "OBLKSUM2" */
#define SUM		8

enum { FAILED = 1, REFUSED = 2 };

struct frame {
	size_t src;	/* offset in the image file */
	size_t csize;	/* compressed size; 0: a sparse squashfs block, zeros */
	off_t dst;	/* offset on the target */
	size_t dsize;	/* decompressed size */
	int stored;	/* a squashfs block kept uncompressed: copied as it is */
	int skip;	/* OBLKSUM2: unallocated frame, leave target untouched */
	uint64_t sum;	/* XXH64 of the csize bytes */
};

static const uint8_t *image;
static struct frame *frames;
static size_t *order;		/* the frames in the order they are written */
static size_t nframes, max_dsize, max_csize, cached_frames, frame_batch = 1;
static size_t stage_end, drop_start;
static int src_fd = -1, target_fd, serialize_reads, has_skip_map;
static pthread_mutex_t read_mu = PTHREAD_MUTEX_INITIALIZER;
static _Alignas(64) atomic_size_t next_frame;
static atomic_size_t bytes_written, zero_frames;
static atomic_int failed;
static pthread_mutex_t done_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t done_cv;
static int done_count, expected_workers;
/* Thread-nanoseconds, summed over the workers: reading and decoding the source
 * frames, in pwrite, and checking decoded frames for all zeros. */
static atomic_uint_fast64_t decode_ns, write_ns, skip_ns;
static volatile sig_atomic_t writing;

static _Noreturn void die(int status, const char *fmt, ...)
{
	va_list ap;

	fputs("omarchy-image-write: ", stderr);
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
	exit(status);
}

/* The image is mmapped, so a read error on the medium arrives as SIGBUS. */
static void on_sigbus(int sig)
{
	static const char msg[] = "omarchy-image-write: read error on the image\n";

	(void)sig;
	(void)!write(STDERR_FILENO, msg, sizeof(msg) - 1);
	_exit(writing ? FAILED : REFUSED);
}

static uint32_t get_le32(const uint8_t *p)
{
	return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24;
}

static uint16_t get_le16(const uint8_t *p)
{
	return p[0] | p[1] << 8;
}

static uint64_t get_le64(const uint8_t *p)
{
	return get_le32(p) | (uint64_t)get_le32(p + 4) << 32;
}

static void put_le64(uint8_t *p, uint64_t v)
{
	for (int i = 0; i < 8; i++)
		p[i] = v >> 8 * i;
}

static const uint8_t *map_fd(int fd, const char *path, size_t *size)
{
	struct stat st;
	void *p;

	if (fstat(fd, &st) < 0)
		die(REFUSED, "%s: %s", path, strerror(errno));
	if (st.st_size == 0)
		die(REFUSED, "%s: empty", path);
	p = mmap(NULL, st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
	if (p == MAP_FAILED)
		die(REFUSED, "%s: %s", path, strerror(errno));
	*size = st.st_size;
	return p;
}

/* All zero: the first byte is 0 and every byte equals the next one. */
static int all_zero(const uint8_t *p, size_t n)
{
	return p[0] == 0 && memcmp(p, p + 1, n - 1) == 0;
}

/*
 * The inode table, decoded: metadata blocks of up to 8 KiB, each behind a
 * 2-byte header with its size and whether it is compressed, from the table's
 * start to the directory table's.
 */
static uint8_t *squashfs_inodes(uint64_t start, uint64_t end, size_t *len)
{
	uint8_t *out = NULL;
	uint64_t pos = start;
	size_t cap = 0;

	*len = 0;
	while (pos < end) {
		uint16_t h;
		size_t c, n;

		if (pos + 2 > end)
			die(REFUSED, "squashfs: inode table runs past the table end");
		h = get_le16(image + pos);
		c = h & ~SQUASHFS_META_STORED;
		pos += 2;
		if (c == 0 || c > SQUASHFS_METADATA || pos + c > end)
			die(REFUSED, "squashfs: bad metadata block at byte %llu", (unsigned long long)pos - 2);
		if (*len + SQUASHFS_METADATA > cap) {
			cap = cap ? 2 * cap : 16 * SQUASHFS_METADATA;
			out = realloc(out, cap);
			if (!out)
				die(REFUSED, "out of memory");
		}
		if (h & SQUASHFS_META_STORED) {
			memcpy(out + *len, image + pos, c);
			n = c;
		} else {
			n = ZSTD_decompress(out + *len, SQUASHFS_METADATA, image + pos, c);
			if (ZSTD_isError(n))
				die(REFUSED, "squashfs: inode table: %s", ZSTD_getErrorName(n));
		}
		*len += n;
		pos += c;
	}
	return out;
}

/*
 * The frames are the data blocks of the squashfs's one file,
 * read from its inode. mksquashfs writes a directory's entries before the
 * directory, so with one file and the root directory the file's inode comes
 * first. Its blocks lie back to back from start_block, each the size its list
 * entry gives; a 0 entry is a block of zeros that was never stored.
 */
static off_t squashfs_frames(size_t size)
{
	const uint8_t *sb = image;
	uint64_t file_size, start, used, end, pos;
	size_t len, head, k, bs;
	uint16_t blog;
	uint32_t frag;
	uint8_t *in;
	off_t dst = 0;

	if (size < SQUASHFS_SUPER || get_le32(sb) != SQUASHFS_MAGIC ||
	    get_le16(sb + 28) != 4 || get_le16(sb + 30) != 0)
		die(REFUSED, "not a squashfs 4.0 image");
	if (get_le16(sb + 20) != SQUASHFS_ZSTD)
		die(REFUSED, "squashfs: compressed with %u, not zstd", get_le16(sb + 20));
	if (get_le32(sb + 4) != 2)
		die(REFUSED, "squashfs: %u inodes, not one file in the root directory", get_le32(sb + 4));
	bs = get_le32(sb + 12);
	blog = get_le16(sb + 22);
	used = get_le64(sb + 40);
	start = get_le64(sb + 64);
	end = get_le64(sb + 72);
	/* 4 KiB, which is ALIGN, to 16 MiB, which is MAX_FRAME */
	if (blog < 12 || blog > 24 || bs != ((size_t)1 << blog) || used > size ||
	    start < SQUASHFS_SUPER || start >= end || end > used)
		die(REFUSED, "squashfs: bad superblock");

	in = squashfs_inodes(start, end, &len);
	if (len < 16)
		die(REFUSED, "squashfs: empty inode table");
	switch (get_le16(in)) {
	case SQUASHFS_LREG_TYPE:
		if (len < 56)
			die(REFUSED, "squashfs: short inode");
		pos = get_le64(in + 16);
		file_size = get_le64(in + 24);
		frag = get_le32(in + 44);
		head = 56;
		break;
	case SQUASHFS_REG_TYPE:
		if (len < 32)
			die(REFUSED, "squashfs: short inode");
		pos = get_le32(in + 16);
		frag = get_le32(in + 20);
		file_size = get_le32(in + 28);
		head = 32;
		break;
	default:
		die(REFUSED, "squashfs: the first inode is not a regular file");
	}
	if (frag != SQUASHFS_INVALID_FRAG)
		die(REFUSED, "squashfs: the file ends in a fragment (build it with -no-fragments)");
	/* Bounds on what the inode claims, so no sum below can wrap: the
	 * blocks lie between the superblock and the inode table, and the file
	 * is no bigger than off_t, as the kernel's own reader requires. */
	if (pos < SQUASHFS_SUPER || pos > start)
		die(REFUSED, "squashfs: blocks start at byte %llu, outside the data", (unsigned long long)pos);
	if (file_size == 0 || file_size % ALIGN || file_size > INT64_MAX)
		die(REFUSED, "squashfs: the file is %llu bytes, not a multiple of %d",
		    (unsigned long long)file_size, ALIGN);
	nframes = file_size / bs + (file_size % bs != 0);
	if (len < head + nframes * 4)
		die(REFUSED, "squashfs: block list runs past the inode table");

	frames = calloc(nframes, sizeof(*frames));
	if (!frames)
		die(REFUSED, "out of memory");
	for (k = 0; k < nframes; k++) {
		uint32_t e = get_le32(in + head + k * 4);
		size_t c = e & ~SQUASHFS_BLOCK_STORED;
		size_t d = file_size - dst < bs ? file_size - dst : bs;

		if (c > MAX_FRAME || c > start - pos)
			die(REFUSED, "squashfs: block %zu: %zu bytes at byte %llu", k, c, (unsigned long long)pos);
		if ((e & SQUASHFS_BLOCK_STORED) && c != d)
			die(REFUSED, "squashfs: stored block %zu is %zu bytes, not %zu", k, c, d);
		frames[k] = (struct frame){ pos, c, dst, d, !!(e & SQUASHFS_BLOCK_STORED), 0, 0 };
		if (d > max_dsize)
			max_dsize = d;
		if (c > max_csize)
			max_csize = c;
		pos += c;
		dst += d;
	}
	free(in);
	return dst;
}

/* The sums (and optional skip map) seal() put at the end, after the squashfs. */
static void read_sums(size_t size)
{
	uint64_t used = get_le64(image + 40);
	uint64_t magic = get_le64(image + size - SUM);
	size_t avail = size - used, k;

	has_skip_map = 0;
	if (magic == SUMS_MAGIC) {
		if (avail / SUM <= nframes)
			die(REFUSED, "no block checksums: not an image sealed by omarchy-image-write");
		for (k = 0; k < nframes; k++)
			frames[k].sum = get_le64(image + size - SUM - (nframes - k) * SUM);
		return;
	}
	if (magic == SUMS_MAGIC2) {
		size_t bm_len = (nframes + 7) / 8;
		size_t tail = bm_len + (nframes + 2) * SUM;
		const uint8_t *bm;

		if (avail < tail)
			die(REFUSED, "no block checksums: truncated skip map trailer");
		bm = image + size - tail;
		if (XXH64(bm, bm_len, 0) != get_le64(bm + bm_len))
			die(FAILED, "skip map checksum mismatch: corrupted image");
		if ((nframes & 7) && (bm[bm_len - 1] & (uint8_t)~((1u << (nframes & 7)) - 1u)))
			die(REFUSED, "skip map has unused trailing bits set");
		has_skip_map = 1;
		for (k = 0; k < nframes; k++) {
			frames[k].skip = (bm[k >> 3] >> (k & 7)) & 1;
			frames[k].sum = get_le64(bm + bm_len + SUM + k * SUM);
		}
		return;
	}
	die(REFUSED, "no block checksums: not an image sealed by omarchy-image-write");
}

static uint64_t now_ns(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static int pread_all(int fd, uint8_t *p, size_t n, off_t off)
{
	while (n) {
		ssize_t r = pread(fd, p, n, off);

		if (r < 0 && errno == EINTR)
			continue;
		if (r <= 0)
			return r < 0 ? -errno : -EIO;
		p += r;
		n -= r;
		off += r;
	}
	return 0;
}

static int pwrite_all(int fd, const uint8_t *p, size_t n, off_t off)
{
	while (n) {
		ssize_t r = pwrite(fd, p, n, off);

		if (r < 0 && errno == EINTR)
			continue;
		if (r <= 0)
			return r < 0 ? -errno : -EIO;
		p += r;
		n -= r;
		off += r;
	}
	return 0;
}

static void fail(const char *fmt, ...)
{
	va_list ap;

	if (atomic_exchange(&failed, 1))
		return;		/* the first error is the one worth reading */
	fputs("omarchy-image-write: ", stderr);
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
}

/*
 * Drop consumed uncached source pages behind the sequential reader (under
 * read_mu). Reads are strictly monotonic in src and DONTNEED on uncached pages
 * is a no-op; aligning down to a page boundary keeps any partial trailing page
 * shared with the next frame warm.
 */
static void drop_behind(size_t src_end, size_t page)
{
	size_t end = src_end & ~(page - 1);

	if (end > drop_start && end - drop_start >= DROP_WINDOW) {
		posix_fadvise(src_fd, (off_t)drop_start, (off_t)(end - drop_start),
			      POSIX_FADV_DONTNEED);
		drop_start = end;
	}
}

/* One worker thread: its buffers, the frames it has taken, and its share of
 * the totals, added up once at the end. */
struct worker {
	ZSTD_DCtx *dctx;
	uint8_t *buf, *cbuf;	/* the decoded frame, aligned for O_DIRECT; the compressed one */
	size_t next, end;	/* its batch, in order[] */
	size_t page;
	uint64_t decode, write, skip;
	size_t bytes, zeros;
};

static int read_frame(struct worker *w, const struct frame *f)
{
	if (f->csize == 0 || f->skip)
		return 0;
	return pread_all(src_fd, f->stored ? w->buf : w->cbuf, f->csize, (off_t)f->src);
}

/*
 * Take the next frame and read it. NULL when there is none left or a worker
 * has failed.
 *
 * Uncached frames are read in file order under a lock, so kernel readahead
 * stays sequential; decode and O_DIRECT pwrite() still run in parallel.
 * Cached frames are taken in batches and read in parallel.
 */
static const struct frame *take_frame(struct worker *w, int *err)
{
	const struct frame *f = NULL;

	if (atomic_load(&failed))
		return NULL;
	if (serialize_reads) {
		pthread_mutex_lock(&read_mu);
		w->next = atomic_fetch_add(&next_frame, 1);
		if (w->next < stage_end && !atomic_load(&failed)) {
			f = &frames[order[w->next]];
			*err = read_frame(w, f);
			if (!*err && !f->skip && f->csize > 0)
				drop_behind(f->src + f->csize, w->page);
		}
		pthread_mutex_unlock(&read_mu);
		return atomic_load(&failed) ? NULL : f;
	}
	if (w->next == w->end) {
		w->next = atomic_fetch_add(&next_frame, frame_batch);
		if (w->next >= stage_end)
			return NULL;
		w->end = w->next + frame_batch < stage_end ? w->next + frame_batch : stage_end;
	}
	f = &frames[order[w->next++]];
	*err = read_frame(w, f);
	return f;
}

/* Decode a frame that was read since t0, and write it unless it is zeros. */
static int decode_and_write(struct worker *w, const struct frame *f, int err, uint64_t t0)
{
	size_t k = f - frames, n;
	uint64_t t1;

	if (has_skip_map ? f->skip : f->csize == 0) {
		w->zeros++;
		w->skip += now_ns() - t0;
		return 0;
	}
	if (f->csize == 0) {
		memset(w->buf, 0, f->dsize);
		n = f->dsize;
		t1 = now_ns();
		w->decode += t1 - t0;
	} else {
		if (err) {
			fail("frame %zu: read at byte %zu: %s", k, f->src, strerror(-err));
			return -1;
		}
		if (XXH64(f->stored ? w->buf : w->cbuf, f->csize, 0) != f->sum) {
			fail("frame %zu: the install medium returned bad data at byte %zu: "
			     "try another port or stick, or re-flash it", k, f->src);
			return -1;
		}
		n = f->stored ? f->dsize : ZSTD_decompressDCtx(w->dctx, w->buf, f->dsize, w->cbuf, f->csize);
		t1 = now_ns();
		w->decode += t1 - t0;
		if (ZSTD_isError(n) || n != f->dsize) {
			fail("frame %zu: %s", k, ZSTD_isError(n) ?
			     ZSTD_getErrorName(n) : "decoded to the wrong size");
			return -1;
		}
		if (!has_skip_map && all_zero(w->buf, n)) {
			w->zeros++;
			w->skip += now_ns() - t1;
			return 0;
		}
	}
	t0 = now_ns();
	w->skip += t0 - t1;
	err = pwrite_all(target_fd, w->buf, n, f->dst);
	w->write += now_ns() - t0;
	if (err) {
		fail("write at byte %lld: %s", (long long)f->dst, strerror(-err));
		return -1;
	}
	w->bytes += n;
	return 0;
}

static void *worker(void *arg)
{
	struct worker w = { .dctx = ZSTD_createDCtx(), .page = sysconf(_SC_PAGESIZE) };
	const struct frame *f;
	uint64_t t0;
	int err = 0;

	(void)arg;
	if (!w.dctx || posix_memalign((void **)&w.buf, ALIGN, max_dsize) ||
	    !(w.cbuf = malloc(max_csize + 1))) {
		fail("out of memory");
	} else {
		do {
			t0 = now_ns();
			f = take_frame(&w, &err);
		} while (f && !decode_and_write(&w, f, err, t0));
	}

	atomic_fetch_add(&bytes_written, w.bytes);
	atomic_fetch_add(&zero_frames, w.zeros);
	atomic_fetch_add(&decode_ns, w.decode);
	atomic_fetch_add(&write_ns, w.write);
	atomic_fetch_add(&skip_ns, w.skip);
	pthread_mutex_lock(&done_mu);
	done_count++;
	if (done_count >= expected_workers)
		pthread_cond_broadcast(&done_cv);
	pthread_mutex_unlock(&done_mu);
	free(w.cbuf);
	free(w.buf);
	ZSTD_freeDCtx(w.dctx);
	return NULL;
}

static uint64_t target_size(int fd, const char *path)
{
	struct stat st;
	uint64_t size;

	if (fstat(fd, &st) < 0)
		die(FAILED, "%s: %s", path, strerror(errno));
	if (S_ISREG(st.st_mode))
		return st.st_size;
	if (S_ISBLK(st.st_mode) && ioctl(fd, BLKGETSIZE64, &size) == 0)
		return size;
	die(FAILED, "%s: not a block device or a regular file", path);
}

/*
 * The order to write the frames in: the ones whose compressed bytes the page
 * cache already holds first, then the rest in file order. On a machine whose
 * RAM cannot hold the whole image, the boot-time verify leaves only the tail
 * cached; walking those cached frames newest-first (descending) without
 * sequential readahead avoids evicting the warm tail from its oldest LRU edge
 * if startup allocations already trimmed the front of it. The uncached frames
 * are then read sequentially, so the kernel reads ahead and drops each page
 * once it has been decoded.
 */
static int frame_cached(const unsigned char *vec, const struct frame *f, size_t page)
{
	size_t p, end;

	if (f->csize == 0 || f->skip)
		return 1;
	p = f->src / page;
	end = (f->src + f->csize + page - 1) / page;

	while (p < end && (vec[p] & 1))
		p++;
	return p == end;
}

/*
 * Which pages of the image the page cache holds, taken before this tool reads
 * any of it: reading the inode table faults in its surroundings too (btrfs
 * reads ahead at least 4 MiB), which says nothing about what the verify left.
 */
static unsigned char *cache_snapshot(size_t size)
{
	size_t page = sysconf(_SC_PAGESIZE);
	unsigned char *vec = malloc((size + page - 1) / page);

	if (vec && mincore((void *)image, size, vec) == 0)
		return vec;
	free(vec);
	return NULL;
}

static void plan_order(unsigned char *vec)
{
	size_t page = sysconf(_SC_PAGESIZE), k, n = 0;

	order = malloc(nframes * sizeof(*order));
	if (!order)
		die(REFUSED, "out of memory");
	if (vec) {
		for (k = 0; k < nframes; k++)
			if (frame_cached(vec, &frames[k], page))
				order[n++] = k;
		cached_frames = n;
		if (cached_frames > 0 && cached_frames < nframes) {
			for (k = 0; k < cached_frames / 2; k++) {
				size_t tmp = order[k];
				order[k] = order[cached_frames - 1 - k];
				order[cached_frames - 1 - k] = tmp;
			}
		}
		for (k = 0; k < nframes; k++)
			if (!frame_cached(vec, &frames[k], page))
				order[n++] = k;
	} else {
		for (k = 0; k < nframes; k++)
			order[k] = k;
	}
	free(vec);
}

/*
 * With OMARCHY_IMAGE_WRITE_PROGRESS set to a file, "<frames taken> <frames>"
 * goes there four times a second and once more as soon as the workers are done,
 * for the installer's progress bar. Best effort: a sample that cannot be
 * written is skipped, and a reader may see the file empty between two samples.
 *
 * The wait between samples ends when the workers are done. A plain sleep kept
 * the tool alive until its next quarter second after the last frame was
 * written: 0.94 s of writing took 1.00 s on a Dell XPS 16.
 */
static void report_progress(const char *path)
{
	char line[64];
	size_t k;
	int fd, n, done;

	for (;;) {
		struct timespec ts;

		pthread_mutex_lock(&done_mu);
		done = done_count >= expected_workers;
		pthread_mutex_unlock(&done_mu);

		k = atomic_load(&next_frame);
		n = snprintf(line, sizeof(line), "%zu %zu\n", k < stage_end ? k : stage_end, nframes);
		fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
		if (fd >= 0) {
			if (write(fd, line, n) != n) {
				/* a skipped sample */
			}
			close(fd);
		}
		if (done)
			break;

		clock_gettime(CLOCK_MONOTONIC, &ts);
		ts.tv_nsec += 250000000;
		if (ts.tv_nsec >= 1000000000) {
			ts.tv_sec++;
			ts.tv_nsec -= 1000000000;
		}
		pthread_mutex_lock(&done_mu);
		while (done_count < expected_workers) {
			if (pthread_cond_timedwait(&done_cv, &done_mu, &ts) == ETIMEDOUT)
				break;
		}
		pthread_mutex_unlock(&done_mu);
	}
}

static int run_stage(int threads, size_t start, size_t end, int serialize,
		     const char *progress_path)
{
	pthread_t tid[MAX_THREADS];
	size_t batch = (end - start) / ((size_t)threads * MAX_BATCH);
	int i, started;

	atomic_store(&next_frame, start);
	stage_end = end;
	serialize_reads = serialize;
	frame_batch = batch < 1 ? 1 : batch > MAX_BATCH ? MAX_BATCH : batch;
	done_count = 0;
	expected_workers = threads;
	drop_start = 0;

	for (i = 0; i < threads; i++)
		if (pthread_create(&tid[i], NULL, worker, NULL))
			break;
	if (i == 0)
		die(FAILED, "cannot start a thread");
	started = i;
	if (started < threads) {
		pthread_mutex_lock(&done_mu);
		expected_workers = started;
		if (done_count >= expected_workers)
			pthread_cond_broadcast(&done_cv);
		pthread_mutex_unlock(&done_mu);
	}
	if (progress_path)
		report_progress(progress_path);
	while (i--)
		pthread_join(tid[i], NULL);
	return started;
}

static int write_image(const char *path, const char *target, int threads)
{
	pthread_condattr_t cattr;
	uint64_t t0, t1, t2, t3;
	unsigned char *cached;
	const char *progress = getenv("OMARCHY_IMAGE_WRITE_PROGRESS");
	size_t size;
	off_t total;
	int started = 0;

	t0 = now_ns();
	src_fd = open(path, O_RDONLY | O_CLOEXEC);
	if (src_fd < 0)
		die(REFUSED, "%s: %s", path, strerror(errno));
	image = map_fd(src_fd, path, &size);
	cached = cache_snapshot(size);
	total = squashfs_frames(size);
	read_sums(size);
	plan_order(cached);
	/*
	 * Unmap before workers start and read frames with pread() in batches:
	 * faulting a multi-GiB mmap from 16 threads contends on pte_offset_map_lock
	 * (warm) and __filemap_add_folio's xa_lock (cold), shatters cold readahead
	 * into ~9 KiB requests, and leaves ~90 ms of exit_mmap PTE teardown after
	 * the write finishes. Unmapping now touches zero data PTEs.
	 */
	munmap((void *)image, size);
	image = NULL;

	/*
	 * O_DIRECT, so the data goes straight to the drive instead of piling up
	 * as dirty page cache for fsync to flush. O_EXCL, so the kernel refuses
	 * a block device that is mounted or otherwise in use (EBUSY).
	 */
	target_fd = open(target, O_WRONLY | O_DIRECT | O_EXCL | O_CLOEXEC);
	if (target_fd < 0)
		die(FAILED, "%s: %s", target, strerror(errno));
	if (target_size(target_fd, target) < (uint64_t)total)
		die(FAILED, "%s: smaller than the %lld-byte image", target, (long long)total);

	pthread_condattr_init(&cattr);
	pthread_condattr_setclock(&cattr, CLOCK_MONOTONIC);
	pthread_cond_init(&done_cv, &cattr);
	pthread_condattr_destroy(&cattr);

	writing = 1;
	t1 = now_ns();
	if (cached_frames == nframes) {
		/* High-RAM fast path: everything is in page cache; zero locks, zero fadvise drops. */
		started = run_stage(threads, 0, nframes, 0, progress);
	} else {
		/*
		 * Low-RAM / cold path: drain cached frames in parallel, drop
		 * their page cache once, then stream uncached frames sequentially
		 * under read_mu while workers decode and pwrite() in parallel.
		 */
		if (cached_frames > 0) {
			posix_fadvise(src_fd, 0, 0, POSIX_FADV_RANDOM);
			started = run_stage(threads, 0, cached_frames, 0, progress);
			if (!atomic_load(&failed))
				posix_fadvise(src_fd, 0, 0, POSIX_FADV_DONTNEED);
		}
		if (!atomic_load(&failed)) {
			posix_fadvise(src_fd, 0, 0, POSIX_FADV_SEQUENTIAL);
			int s2 = run_stage(threads, cached_frames, nframes, 1, progress);

			if (s2 > started)
				started = s2;
			posix_fadvise(src_fd, 0, 0, POSIX_FADV_DONTNEED);
		}
	}
	pthread_cond_destroy(&done_cv);
	close(src_fd);
	t2 = now_ns();
	if (atomic_load(&failed))
		return FAILED;
	if (fsync(target_fd) || close(target_fd))
		die(FAILED, "%s: %s", target, strerror(errno));
	t3 = now_ns();

	fprintf(stderr, "omarchy-image-write: wrote %.2f of %.2f GiB (%zu frames, %zu zero, %zu cached, %d threads) in %.2f s\n",
		atomic_load(&bytes_written) / 1073741824.0, total / 1073741824.0, nframes,
		atomic_load(&zero_frames), cached_frames, started, (t3 - t0) / 1e9);
	/*
	 * Where the time went: before the first frame, the frames, the final
	 * flush; and the workers' thread-seconds, so a slow install says whether
	 * the drive (writing) or the CPU (decoding) held it up.
	 */
	fprintf(stderr, "omarchy-image-write: setup %.3f s, frames %.3f s (%.2f GiB/s), fsync %.3f s; "
		"thread-seconds decoding %.2f, writing %.2f, skipping %.2f, of %.2f\n",
		(t1 - t0) / 1e9, (t2 - t1) / 1e9,
		t2 > t1 ? atomic_load(&bytes_written) / 1073741824.0 / ((t2 - t1) / 1e9) : 0,
		(t3 - t2) / 1e9, atomic_load(&decode_ns) / 1e9, atomic_load(&write_ns) / 1e9,
		atomic_load(&skip_ns) / 1e9, started * (t2 - t1) / 1e9);
	return 0;
}

static int seal(const char *path, const char *skip_map_path)
{
	size_t size, bm_len = 0, tail, len, k;
	uint64_t magic;
	uint8_t *end, *sums;
	int fd, bm_fd = -1;

	fd = open(path, O_RDWR | O_CLOEXEC);
	if (fd < 0)
		die(REFUSED, "%s: %s", path, strerror(errno));
	image = map_fd(fd, path, &size);
	squashfs_frames(size);
	magic = get_le64(image + size - SUM);
	if (magic == SUMS_MAGIC || magic == SUMS_MAGIC2)
		die(REFUSED, "%s: already sealed", path);

	if (skip_map_path) {
		struct stat bm_st;

		bm_len = (nframes + 7) / 8;
		bm_fd = open(skip_map_path, O_RDONLY | O_CLOEXEC);
		if (bm_fd < 0)
			die(REFUSED, "%s: %s", skip_map_path, strerror(errno));
		if (fstat(bm_fd, &bm_st) < 0)
			die(REFUSED, "%s: %s", skip_map_path, strerror(errno));
		if (!S_ISREG(bm_st.st_mode))
			die(REFUSED, "%s: not a regular file", skip_map_path);
		if (bm_st.st_size != (off_t)bm_len)
			die(REFUSED, "%s: %lld bytes, expected %zu for %zu frames",
			    skip_map_path, (long long)bm_st.st_size, bm_len, nframes);
		tail = bm_len + (nframes + 2) * SUM;
	} else {
		tail = (nframes + 1) * SUM;
	}

	len = tail + (-(size + tail) % ALIGN);
	end = calloc(1, len);
	if (!end)
		die(FAILED, "out of memory");
	if (skip_map_path) {
		uint8_t *bm = end + len - tail;
		int err = pread_all(bm_fd, bm, bm_len, 0);

		close(bm_fd);
		if (err)
			die(REFUSED, "%s: %s", skip_map_path, strerror(-err));
		if ((nframes & 7) && (bm[bm_len - 1] & (uint8_t)~((1u << (nframes & 7)) - 1u)))
			die(REFUSED, "%s: unused trailing bits must be zero", skip_map_path);
		put_le64(bm + bm_len, XXH64(bm, bm_len, 0));
		sums = bm + bm_len + SUM;
	} else {
		sums = end + len - tail;
	}
	for (k = 0; k < nframes; k++)
		put_le64(sums + k * SUM, XXH64(image + frames[k].src, frames[k].csize, 0));
	put_le64(sums + nframes * SUM, skip_map_path ? SUMS_MAGIC2 : SUMS_MAGIC);
	writing = 1;
	errno = -pwrite_all(fd, end, len, size);
	if (errno || close(fd))
		die(FAILED, "%s: %s", path, strerror(errno));
	free(end);
	return 0;
}

int main(int argc, char **argv)
{
	signal(SIGBUS, on_sigbus);

	if (argc == 3 && !strcmp(argv[1], "seal"))
		return seal(argv[2], NULL);
	if (argc == 5 && !strcmp(argv[1], "seal") && !strcmp(argv[3], "--skip-map"))
		return seal(argv[2], argv[4]);
	if ((argc == 4 || argc == 5) && !strcmp(argv[1], "write-squashfs")) {
		long cpus = sysconf(_SC_NPROCESSORS_ONLN);
		int threads = cpus < 4 ? 4 : cpus > 16 ? 16 : cpus;

		if (argc == 5) {
			char *end;
			long n;

			errno = 0;
			n = strtol(argv[4], &end, 10);
			threads = errno || end == argv[4] || *end || n < 1 || n > MAX_THREADS ? 0 : n;
		}
		if (threads < 1 || threads > MAX_THREADS)
			die(REFUSED, "threads: 1 to %d", MAX_THREADS);
		return write_image(argv[2], argv[3], threads);
	}
	die(REFUSED, "usage: omarchy-image-write write-squashfs IMAGE.sfs TARGET [THREADS]\n"
	    "       omarchy-image-write seal IMAGE.sfs [--skip-map BITMAP]");
}
