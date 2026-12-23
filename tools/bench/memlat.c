
#define _GNU_SOURCE
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static uint64_t x = 88172645463325252ull; static uint64_t rn(void) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; return x; }
/*
 * Memory latency: follow a random chain of pointers, one node every <bytes>.
 *   memlat <GB> <huge pages 0/1> <cpu> <rounds> <bytes per node> [rest]
 * Real pointers matter: with a constant value in memory the M5 guesses the loaded value and runs ahead,
 * which shows 55 ns where the memory takes 120. Pick the page size in
 * /sys/kernel/mm/transparent_hugepage/hugepages-*kB/enabled.
 */
int main(int c, char **v) { int cpu = atoi(v[3]); cpu_set_t p; CPU_ZERO(&p); CPU_SET(cpu, &p); sched_setaffinity(0, sizeof p, &p); size_t z = strtoul(v[1], 0, 0) << 30, h = 32ul << 20, st = strtoul(v[5], 0, 0), n = z / st;
	char *a = mmap(0, z + h, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0); a = (char *)(((uintptr_t)a + h - 1) & ~(h - 1)); madvise(a, z, atoi(v[2]) ? MADV_HUGEPAGE : MADV_NOHUGEPAGE); uint32_t *o = malloc(n * 4); for (size_t i = 0; i < n; i++) o[i] = i; for (size_t i = n - 1; i; i--) { size_t j = rn() % i; uint32_t t = o[i]; o[i] = o[j]; o[j] = t; }
#define AT(i) (a + (size_t)o[i] * st + ((size_t)o[i] * 2654435761u >> 7) % (st / 128) * 128)
	for (size_t i = 0; i < n; i++) *(char **)AT(i) = AT((i + 1) % n);
	char *q = AT(0); free(o); if (c > 6) usleep(3000000);
	for (int r = 0; r < atoi(v[4]); r++) { double t = now(); long k = 5000000; for (long i = 0; i < k; i++) q = *(char *volatile *)q; printf("%.1f ", (now() - t) / k * 1e9); fflush(stdout); } puts(q ? "" : "!"); return 0; }
