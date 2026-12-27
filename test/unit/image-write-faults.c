/*
 * Preloaded into omarchy-image-write by image-write-test.sh, to make a system
 * call fail the way a bad drive or stick does.
 *
 *   FAULT="pwrite 2 EIO"           the third pwrite fails
 *   FAULT="pread 0 short"          the first pread returns part of what it was asked for
 *   FAULT="pwrite 0 zero"          the first pwrite returns 0
 *   FAULT="pthread_create 1 EAGAIN" every thread after the first fails to start
 *   FAULT="fsync 0 EIO"
 *   FAULT="fstat 0 grow"           the first fstat says the file is 1 MiB longer
 *   FAULT="mincore 0 ENOMEM"
 *   FAULT="alloc 3"                the fourth malloc, calloc, realloc or posix_memalign fails
 *   FAULT_LOG=FILE                 appends "open FLAGS", "pwrite", "fsync" and "drop OFFSET SIZE"
 *                                  (POSIX_FADV_DONTNEED on the image) as they happen
 *   FAULT_TRACE=FILE               appends "fadvise ADVICE" and "pread OFFSET" on the image
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#define REAL(name) ((__typeof__(&name))dlsym(RTLD_NEXT, #name))

static void record_to(const char *env, const char *fmt, va_list ap)
{
	const char *path = getenv(env);
	char line[64];
	int fd, n;

	if (!path)
		return;
	n = vsnprintf(line, sizeof(line), fmt, ap);
	fd = REAL(open)(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
	if (fd < 0 || write(fd, line, n) != n)
		abort();
	close(fd);
}

static void record(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	record_to("FAULT_LOG", fmt, ap);
	va_end(ap);
}

static void trace(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	record_to("FAULT_TRACE", fmt, ap);
	va_end(ap);
}

/* The fault for this call of `call`, NULL for none. */
static const char *fault(const char *call, atomic_int *count)
{
	static _Thread_local char name[32], kind[32];
	const char *spec = getenv("FAULT");
	int at, n = atomic_fetch_add(count, 1);

	if (!spec || sscanf(spec, "%31s %d %31s", name, &at, kind) != 3 || strcmp(name, call))
		return NULL;
	if (!strcmp(call, "pthread_create") ? n < at : n != at)
		return NULL;
	return kind;
}

static int error(const char *kind)
{
	if (!strcmp(kind, "EIO"))
		return EIO;
	if (!strcmp(kind, "EINTR"))
		return EINTR;
	if (!strcmp(kind, "ENOSPC"))
		return ENOSPC;
	if (!strcmp(kind, "EAGAIN"))
		return EAGAIN;
	if (!strcmp(kind, "ENOMEM"))
		return ENOMEM;
	abort();
}

int open(const char *path, int flags, ...)
{
	mode_t mode = 0;
	va_list ap;

	if (flags & O_CREAT) {
		va_start(ap, flags);
		mode = va_arg(ap, mode_t);
		va_end(ap);
	}
	if ((flags & O_ACCMODE) == O_WRONLY && !(flags & O_CREAT))
		record("open%s%s\n", flags & O_DIRECT ? " O_DIRECT" : "", flags & O_EXCL ? " O_EXCL" : "");
	return REAL(open)(path, flags, mode);
}

ssize_t pread(int fd, void *buf, size_t n, off_t off)
{
	static atomic_int count;
	const char *kind = fault("pread", &count);

	if (getenv("FAULT_TRACE") && (fcntl(fd, F_GETFL) & O_ACCMODE) == O_RDONLY)
		trace("pread %lld\n", (long long)off);
	if (!kind)
		return REAL(pread)(fd, buf, n, off);
	if (!strcmp(kind, "zero"))
		return 0;
	if (!strcmp(kind, "short"))
		return REAL(pread)(fd, buf, n / 2, off);
	errno = error(kind);
	return -1;
}

ssize_t pwrite(int fd, const void *buf, size_t n, off_t off)
{
	static atomic_int count;
	const char *kind = fault("pwrite", &count);

	record("pwrite\n");
	if (!kind)
		return REAL(pwrite)(fd, buf, n, off);
	if (!strcmp(kind, "zero"))
		return 0;
	if (!strcmp(kind, "short"))	/* a whole sector, as O_DIRECT would */
		return REAL(pwrite)(fd, buf, 4096, off);
	errno = error(kind);
	return -1;
}

int fsync(int fd)
{
	static atomic_int count;
	const char *kind = fault("fsync", &count);

	record("fsync\n");
	if (!kind)
		return REAL(fsync)(fd);
	errno = error(kind);
	return -1;
}

int pthread_create(pthread_t *t, const pthread_attr_t *attr, void *(*fn)(void *), void *arg)
{
	static atomic_int count;
	const char *kind = fault("pthread_create", &count);

	return kind ? error(kind) : REAL(pthread_create)(t, attr, fn, arg);
}

int fstat(int fd, struct stat *st)
{
	static atomic_int count;
	const char *kind = fault("fstat", &count);
	int r = REAL(fstat)(fd, st);

	if (!r && kind && !strcmp(kind, "grow"))
		st->st_size += 1 << 20;
	return r;
}

int mincore(void *addr, size_t n, unsigned char *vec)
{
	static atomic_int count;
	const char *kind = fault("mincore", &count);

	if (!kind)
		return REAL(mincore)(addr, n, vec);
	errno = error(kind);
	return -1;
}

int posix_fadvise(int fd, off_t off, off_t n, int advice)
{
	if ((fcntl(fd, F_GETFL) & O_ACCMODE) == O_RDONLY) {
		if (advice == POSIX_FADV_DONTNEED) {
			record("drop %lld %lld\n", (long long)off, (long long)n);
			trace("fadvise DONTNEED\n");
		} else if (advice == POSIX_FADV_RANDOM) {
			trace("fadvise RANDOM\n");
		} else if (advice == POSIX_FADV_SEQUENTIAL) {
			trace("fadvise SEQUENTIAL\n");
		}
	}
	return REAL(posix_fadvise)(fd, off, n, advice);
}

/* dlsym and thread-local variables allocate, so this uses neither. */
void *__libc_malloc(size_t n);
void *__libc_calloc(size_t k, size_t n);
void *__libc_realloc(void *p, size_t n);
void *__libc_memalign(size_t align, size_t n);

static int no_memory(void)
{
	static atomic_int count;
	const char *spec = getenv("FAULT");

	if (!spec || strncmp(spec, "alloc ", 6) || atomic_fetch_add(&count, 1) != atoi(spec + 6))
		return 0;
	errno = ENOMEM;
	return 1;
}

void *malloc(size_t n)
{
	return no_memory() ? NULL : __libc_malloc(n);
}

void *calloc(size_t k, size_t n)
{
	return no_memory() ? NULL : __libc_calloc(k, n);
}

void *realloc(void *p, size_t n)
{
	return no_memory() ? NULL : __libc_realloc(p, n);
}

int posix_memalign(void **p, size_t align, size_t n)
{
	if (no_memory() || !(*p = __libc_memalign(align, n)))
		return ENOMEM;
	return 0;
}

/* Override _SC_NPROCESSORS_ONLN when FAULT_NCPUS is set, for default thread tests. */
long sysconf(int name)
{
	if (name == _SC_NPROCESSORS_ONLN) {
		const char *ncpus = getenv("FAULT_NCPUS");

		if (ncpus)
			return strtol(ncpus, NULL, 10);
	}
	return REAL(sysconf)(name);
}
