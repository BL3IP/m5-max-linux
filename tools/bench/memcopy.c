// SPDX-License-Identifier: MIT
/* Is the C library's memcpy and memset good on an Apple M5? Compares it with loops written for the
 * CPU: NEON with 128 bytes per step, non-temporal pairs, DC ZVA, and SME2 streaming vectors.
 * Build: clang -O2 -mcpu=apple-m5 memcopy.c -o memcopy     Run: taskset -c 12 ./memcopy */
#include <arm_neon.h>
#include <arm_sme.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef void copy_fn(uint8_t *restrict d, const uint8_t *restrict s, size_t n);

static double now(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec + t.tv_nsec / 1e9;
}

static void libc_copy(uint8_t *restrict d, const uint8_t *restrict s, size_t n) { memcpy(d, s, n); }
static void libc_set(uint8_t *restrict d, const uint8_t *restrict s, size_t n) { (void)s; memset(d, 0, n); }
static void libc_set1(uint8_t *restrict d, const uint8_t *restrict s, size_t n) { (void)s; memset(d, 1, n); }

/* the sizes below are multiples of 256, so the loops need no tail */
static void neon_copy(uint8_t *restrict d, const uint8_t *restrict s, size_t n)
{
	asm volatile("1: ldp q0, q1, [%1]\n ldp q2, q3, [%1, #32]\n ldp q4, q5, [%1, #64]\n ldp q6, q7, [%1, #96]\n"
		     "add %1, %1, #128\n stp q0, q1, [%0]\n stp q2, q3, [%0, #32]\n stp q4, q5, [%0, #64]\n stp q6, q7, [%0, #96]\n"
		     "add %0, %0, #128\n subs %2, %2, #128\n b.ne 1b"
		     : "+r"(d), "+r"(s), "+r"(n) :: "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7", "memory", "cc");
}

static void nontemporal_copy(uint8_t *restrict d, const uint8_t *restrict s, size_t n)
{
	asm volatile("1: ldnp q0, q1, [%1]\n ldnp q2, q3, [%1, #32]\n ldnp q4, q5, [%1, #64]\n ldnp q6, q7, [%1, #96]\n"
		     "add %1, %1, #128\n stnp q0, q1, [%0]\n stnp q2, q3, [%0, #32]\n stnp q4, q5, [%0, #64]\n stnp q6, q7, [%0, #96]\n"
		     "add %0, %0, #128\n subs %2, %2, #128\n b.ne 1b"
		     : "+r"(d), "+r"(s), "+r"(n) :: "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7", "memory", "cc");
}

__arm_locally_streaming static void sme_copy(uint8_t *restrict d, const uint8_t *restrict s, size_t n)
{
	svcount_t all = svptrue_c8();
	size_t step = 4 * svcntb();

	for (size_t i = 0; i < n; i += step)
		svst1_u8_x4(all, d + i, svld1_u8_x4(all, s + i));
}

__arm_locally_streaming static void sme_set(uint8_t *restrict d, const uint8_t *restrict s, size_t n)
{
	svcount_t all = svptrue_c8();
	svuint8_t z = svdup_u8(1);
	svuint8x4_t v = svcreate4_u8(z, z, z, z);
	size_t step = 4 * svcntb();

	(void)s;
	for (size_t i = 0; i < n; i += step)
		svst1_u8_x4(all, d + i, v);
}

static size_t zva;

static void zva_set(uint8_t *restrict d, const uint8_t *restrict s, size_t n)
{
	(void)s;
	for (uint8_t *end = d + n; d < end; d += zva)
		asm volatile("dc zva, %0" :: "r"(d) : "memory");
}

static void neon_set(uint8_t *restrict d, const uint8_t *restrict s, size_t n)
{
	(void)s;
	asm volatile("movi v0.16b, #1\n 1: stp q0, q0, [%0]\n stp q0, q0, [%0, #32]\n stp q0, q0, [%0, #64]\n stp q0, q0, [%0, #96]\n"
		     "add %0, %0, #128\n subs %1, %1, #128\n b.ne 1b" : "+r"(d), "+r"(n) :: "v0", "memory", "cc");
}

/* the best of 7 rounds of about 20 ms, in GB/s */
static double speed(copy_fn *fn, uint8_t *d, uint8_t *s, size_t n)
{
	size_t calls = 1;
	double best = 0;

	for (;; calls *= 2) {
		double start = now();

		for (size_t i = 0; i < calls; i++)
			fn(d, s, n);
		if (now() - start > 0.02)
			break;
	}
	for (int r = 0; r < 7; r++) {
		double start = now();

		for (size_t i = 0; i < calls; i++)
			fn(d, s, n);
		double v = calls * n / (now() - start) / 1e9;

		best = v > best ? v : best;
	}
	return best;
}

int main(void)
{
	static const struct { const char *name; copy_fn *fn; int copies; } loops[] = {
		{ "memcpy", libc_copy, 1 }, { "neon", neon_copy, 1 }, { "nontemp", nontemporal_copy, 1 }, { "sme2", sme_copy, 1 },
		{ "memset0", libc_set, 0 }, { "dc zva", zva_set, 0 }, { "memset1", libc_set1, 0 }, { "neon1", neon_set, 0 }, { "sme2 1", sme_set, 0 },
	};
	const size_t count = sizeof(loops) / sizeof(*loops), most = 256ul << 20;
	uint8_t *s = aligned_alloc(1 << 21, most + (1 << 21)), *d = aligned_alloc(1 << 21, most + (1 << 21));
	uint64_t dczid;

	asm("mrs %0, dczid_el0" : "=r"(dczid));
	zva = 4ul << (dczid & 15);
	memset(s, 3, most + (1 << 21));
	memset(d, 4, most + (1 << 21));
	printf("GB/s. DC ZVA clears %zu bytes, a streaming vector has %zu bytes\n%10s", zva, (size_t)svcntsb(), "bytes");
	for (size_t i = 0; i < count; i++)
		printf("%9s", loops[i].name);
	for (int off = 0; off <= 1; off++) {
		printf("\n%s", off ? "source 7 and target 3 bytes off a line:" : "aligned:");
		for (size_t n = 256; n <= most; n *= 4) {
			printf("\n%10zu", n);
			for (size_t i = 0; i < count; i++) {
				if (off && loops[i].fn == zva_set) {
					printf("%9s", "-");
					continue;
				}
				printf("%9.1f", speed(loops[i].fn, d + 3 * off, s + 7 * off, n));
				if (loops[i].copies && memcmp(d + 3 * off, s + 7 * off, n))
					return puts(" WRONG COPY"), 1;
			}
			fflush(stdout);
		}
	}
	puts("");
	return 0;
}
