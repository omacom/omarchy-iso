/*
 * Mutates squashfs images and gives each to the image writer's parser, which
 * must refuse it or place every frame inside the file. The random numbers are
 * the same on every run. image-write-test.sh builds it with the sanitizers and
 * the image in a heap block of its exact size, so a read past it fails.
 *
 *   image-write-fuzz RUNS IMAGE.sfs...
 */
#define _GNU_SOURCE
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>

/* The parser refuses an image by exiting. Come back here instead, and free
 * what it would have left to the exit. */
static jmp_buf refused;
static void *inodes;

static _Noreturn void refuse(int status)
{
	longjmp(refused, status);
}

static void *track_realloc(void *p, size_t n)
{
	return inodes = realloc(p, n);
}

static void track_free(void *p)
{
	if (p == inodes)
		inodes = NULL;
	free(p);
}

/* A refusal prints a line otherwise, one for each run. */
#define fputs(s, f) ((void)(s))
#define vfprintf(f, fmt, ap) ((void)(fmt))
#define fputc(c, f) ((void)(c))
#define exit refuse
#define realloc track_realloc
#define free track_free
#define main image_write_main
#include "../../builder/omarchy-image-write.c"
#undef main
#undef free
#undef realloc
#undef exit
#undef fputc
#undef vfprintf
#undef fputs

static uint64_t state = 0x9e3779b97f4a7c15u;

static uint64_t random64(void)
{
	state ^= state << 13;
	state ^= state >> 7;
	state ^= state << 17;
	return state;
}

/* Half of the changes go to the superblock or the inode table. */
static void mutate(uint8_t *data, size_t size)
{
	static const uint64_t interesting[] = {
		0, 1, 2, 95, 96, 4095, 4096, 8192, 1 << 24, (1 << 24) + 1,
		INT32_MAX, UINT32_MAX, INT64_MAX, UINT64_MAX, -4096,
	};
	size_t start = get_le64(data + 64), changes = 1 + random64() % 4;

	while (changes--) {
		size_t width = (size_t)1 << random64() % 4, at;
		uint64_t value;

		switch (random64() % 4) {
		case 0:
			at = random64() % SQUASHFS_SUPER;
			break;
		case 1:
			at = start < size ? start + random64() % (size - start) : 0;
			break;
		default:
			at = random64() % size;
		}
		if (at + width > size)
			continue;
		value = random64() % 2 ? random64() : random64() % 2 ? size + random64() % 9 - 4 :
			interesting[random64() % (sizeof(interesting) / sizeof(*interesting))];
		memcpy(data + at, &value, width);
	}
}

static void check_frames(size_t size, off_t total)
{
	off_t dst = 0;
	size_t k;

	for (k = 0; k < nframes; k++) {
		const struct frame *f = &frames[k];

		if (f->src > size || f->csize > size - f->src || f->dst != dst ||
		    f->dsize == 0 || f->dsize % ALIGN || f->dsize > max_dsize ||
		    f->csize > max_csize || (f->stored && f->csize != f->dsize) ||
		    (f->skip != 0 && f->skip != 1)) {
			fprintf(stderr, "frame %zu: %zu bytes at byte %zu of %zu to %zu bytes at %lld\n",
				k, f->csize, f->src, size, f->dsize, (long long)f->dst);
			abort();
		}
		dst += f->dsize;
	}
	if (nframes == 0 || dst != total)
		abort();
}

int main(int argc, char **argv)
{
	static size_t placed, turned_down;
	static long run, runs;

	runs = argc > 2 ? atol(argv[1]) : 0;
	for (run = 0; run < runs; run++) {
		static uint8_t *data, *exact;
		static size_t size;
		static FILE *f;

		f = fopen(argv[2 + run % (argc - 2)], "rb");
		if (!f || fseek(f, 0, SEEK_END) || (size = ftell(f)) < SQUASHFS_SUPER)
			return 2;
		rewind(f);
		data = malloc(size);
		if (!data || fread(data, 1, size, f) != size || fclose(f))
			return 2;
		if (run >= argc - 2) {	/* each image once as it is */
			mutate(data, size);
			if (random64() % 8 == 0)
				size = SQUASHFS_SUPER + random64() % (size - SQUASHFS_SUPER + 1);
		}
		exact = malloc(size);
		memcpy(exact, data, size);
		free(data);

		image = exact;
		frames = NULL;
		nframes = max_dsize = max_csize = 0;
		has_skip_map = 0;
		if (!setjmp(refused)) {
			off_t total = squashfs_frames(size);
			read_sums(size);
			check_frames(size, total);
			placed++;
		} else {
			if (run < argc - 2)
				return 2;
			turned_down++;
		}
		free(inodes);
		free(frames);
		free(exact);
		inodes = NULL;
	}
	printf("%zu placed, %zu refused\n", placed, turned_down);
	return placed && turned_down ? 0 : 2;
}
