// SPDX-License-Identifier: MIT
/* Small measurements that run the same on Linux and macOS. cc -O3 parity.c -o parity -lpthread
 *   parity ramp          how long a sleeping core needs to reach 97% of its full speed, microseconds;
 *                        the thread ran at full speed shortly before, and the system may remember that
 *   parity ramp-light    the same after 0.3 s of light work (0.05 ms every 5 ms), like a browser's
 *   parity triad         memory bandwidth of a[i] = b[i] + s * c[i] with all CPUs, GB/s
 *   parity syscall       the cheapest system call, nanoseconds
 *   parity pipe          one byte to another process and back, microseconds
 *   parity write FILE    16 GB in blocks of 1 MB by 16 threads past the cache, GB/s
 *   parity read FILE     the same, reading */
#define _GNU_SOURCE
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static uint64_t now(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1000000000ull + t.tv_nsec;
}

static uint64_t work(uint64_t x)	/* a chain of dependent multiplications: time = cycles */
{
	for (int i = 0; i < 2000; i++)
		x = x * 6364136223846793005ull + 1442695040888963407ull;
	return x;
}

static int by_value(const void *a, const void *b)
{
	uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;

	return (x > y) - (x < y);
}

static uint64_t middle(uint64_t *values, size_t n)
{
	qsort(values, n, sizeof(*values), by_value);
	return values[n / 2];
}

static void light_work(uint64_t *x)
{
	for (int i = 0; i < 60; i++) {
		nanosleep(&(struct timespec){ .tv_nsec = 5000000 }, NULL);
		for (uint64_t end = now() + 50000; now() < end;)
			*x = work(*x);
	}
}

static void ramp_after(int light)
{
	enum { CHUNKS = 200000, ROUNDS = 15 };
	static uint64_t end[CHUNKS], length[CHUNKS], results[ROUNDS];
	uint64_t x = 1;

	for (int r = 0; r < ROUNDS; r++) {
		if (light)
			light_work(&x);
		else
			nanosleep(&(struct timespec){ .tv_nsec = 300000000 }, NULL);
		uint64_t start = now(), last = start, tail[1000];

		for (int i = 0; i < CHUNKS; i++) {
			x = work(x);
			end[i] = now();
			length[i] = end[i] - last;
			last = end[i];
		}
		memcpy(tail, length + CHUNKS - 1000, sizeof(tail));
		uint64_t full = middle(tail, 1000);
		int i = 0;	/* the first of five chunks in a row at full speed */

		for (int good = 0; i < CHUNKS && good < 5; i++)
			good = length[i] * 97 <= full * 100 ? good + 1 : 0;
		results[r] = i < CHUNKS ? end[i >= 5 ? i - 5 : 0] - start : UINT64_MAX;
	}
	printf("%.1f\n", middle(results, ROUNDS) / 1000.0);
	if (x == 42)
		puts("");
}

static void ramp(void)
{
	ramp_after(0);
}

static void ramp_light(void)
{
	ramp_after(1);
}

struct part {
	int number, count;
};

/* Runs fn(part) on count threads and waits. */
static void together(void *(*fn)(void *), int count)
{
	pthread_t threads[256];
	struct part parts[256];

	for (int i = 0; i < count; i++) {
		parts[i] = (struct part){ i, count };
		if (pthread_create(&threads[i], NULL, fn, &parts[i]))
			exit(1);
	}
	for (int i = 0; i < count; i++)
		pthread_join(threads[i], NULL);
}

static double *a, *b, *c;
static const size_t N = 1ull << 28;	/* 2 GB per array, far beyond every cache */

static void *fill(void *arg)
{
	struct part *p = arg;

	for (size_t i = N / p->count * p->number; i < N / p->count * (p->number + 1); i++) {
		a[i] = 0;
		b[i] = i;
		c[i] = 2;
	}
	return NULL;
}

static void *add(void *arg)
{
	struct part *p = arg;

	for (size_t i = N / p->count * p->number; i < N / p->count * (p->number + 1); i++)
		a[i] = b[i] + 3.0 * c[i];
	return NULL;
}

static void triad(void)
{
	int cpus = sysconf(_SC_NPROCESSORS_ONLN);
	double best = 0;

	a = aligned_alloc(1 << 21, N * 8);
	b = aligned_alloc(1 << 21, N * 8);
	c = aligned_alloc(1 << 21, N * 8);
	together(fill, cpus);
	for (int r = 0; r < 12; r++) {
		uint64_t start = now();

		together(add, cpus);
		double speed = 3.0 * 8 * (N / cpus * cpus) / (now() - start);

		best = speed > best ? speed : best;
	}
	printf("%.1f\n", best);
	if (a[7] != 13)
		exit(1);
}

static void syscalls(void)
{
	enum { CALLS = 2000000, ROUNDS = 5 };
	uint64_t results[ROUNDS];

	for (int r = 0; r < ROUNDS; r++) {
		uint64_t start = now();

#pragma GCC diagnostic ignored "-Wdeprecated-declarations"	/* macOS */
		for (int i = 0; i < CALLS; i++)
			syscall(SYS_getppid);
		results[r] = now() - start;
	}
	printf("%.2f\n", (double)middle(results, ROUNDS) / CALLS);
}

static void pipes(void)
{
	enum { TRIPS = 200000 };
	int there[2], back[2];
	char byte = 0;

	if (pipe(there) || pipe(back))
		exit(1);
	pid_t child = fork();

	if (!child) {
		close(there[1]);
		while (read(there[0], &byte, 1) == 1)
			if (write(back[1], &byte, 1) != 1)
				_exit(1);
		_exit(0);
	}
	uint64_t start = now();

	for (int i = 0; i < TRIPS; i++)
		if (write(there[1], &byte, 1) != 1 || read(back[0], &byte, 1) != 1)
			exit(1);
	printf("%.3f\n", (now() - start) / 1000.0 / TRIPS);
	close(there[1]);
	waitpid(child, NULL, 0);
}

static const char *path;
static int writing;
static const off_t BLOCK = 1 << 20, FILE_SIZE = 16ll << 30;

static void *file_part(void *arg)
{
	struct part *p = arg;
	char *data = aligned_alloc(1 << 14, BLOCK);
	int fd;

#ifdef __APPLE__
	fd = open(path, writing ? O_WRONLY : O_RDONLY);
	fcntl(fd, F_NOCACHE, 1);
#else
	fd = open(path, (writing ? O_WRONLY : O_RDONLY) | O_DIRECT);
#endif
	if (fd < 0 || !data) {
		perror(path);
		exit(1);
	}
	for (off_t i = 0; i < BLOCK; i += 8)	/* nothing that the SSD could squeeze */
		*(uint64_t *)(data + i) = work(i + p->number);
	for (off_t at = BLOCK * p->number; at < FILE_SIZE; at += BLOCK * p->count)
		if ((writing ? pwrite(fd, data, BLOCK, at) : pread(fd, data, BLOCK, at)) != BLOCK) {
			perror(path);
			exit(1);
		}
	close(fd);
	free(data);
	return NULL;
}

static void file_speed(void)
{
	int fd = open(path, O_RDWR | O_CREAT, 0600);

	if (fd < 0 || ftruncate(fd, FILE_SIZE)) {
		perror(path);
		exit(1);
	}
	uint64_t start = now();

	together(file_part, 16);
	fsync(fd);
	printf("%.2f\n", (double)FILE_SIZE / (now() - start));
	close(fd);
}

int main(int argc, char **argv)
{
	static const struct { const char *name; void (*run)(void); } tests[] = {
		{ "ramp", ramp }, { "ramp-light", ramp_light },
		{ "triad", triad }, { "syscall", syscalls }, { "pipe", pipes },
	};

	for (size_t i = 0; argc == 2 && i < sizeof(tests) / sizeof(*tests); i++)
		if (!strcmp(argv[1], tests[i].name)) {
			tests[i].run();
			return 0;
		}
	if (argc == 3 && (!strcmp(argv[1], "write") || !strcmp(argv[1], "read"))) {
		writing = argv[1][0] == 'w';
		path = argv[2];
		file_speed();
		return 0;
	}
	fputs("usage: parity ramp | triad | syscall | pipe | write FILE | read FILE\n", stderr);
	return 2;
}
