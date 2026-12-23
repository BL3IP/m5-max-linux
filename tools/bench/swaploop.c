// Swap out one large block and read it back. Hangs on kernels whose swap-in asks for more than a swap cluster.
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <signal.h>
int main(int c, char **v)
{
	size_t kb = c > 1 ? atol(v[1]) : 8192, sz = kb << 10, pg = sysconf(_SC_PAGESIZE), out = 0;
	char path[128]; snprintf(path, sizeof path, "/sys/kernel/mm/transparent_hugepage/hugepages-%zukB/enabled", kb);
	FILE *f = fopen(path, "w"); if (f) { fputs(c > 2 ? v[2] : "madvise", f); fclose(f); } else perror(path);
	size_t pad = c > 3 ? atol(v[3]) * pg : 0; // pages swapped out first, to line the block up in the swap area
	if (pad) { char *q = mmap(0, pad, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0); madvise(q, pad, MADV_NOHUGEPAGE); memset(q, 1, pad); madvise(q, pad, MADV_PAGEOUT); }
	char *m = mmap(0, 2 * sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0), *a = (char *)(((size_t)m + sz - 1) & ~(sz - 1));
	madvise(a, sz, MADV_HUGEPAGE); memset(a, 5, sz);
	// A page table entry that differs makes the kernel split the block and swap its pages out in order
	mprotect(a + pg, pg, PROT_READ); mprotect(a + pg, pg, PROT_READ | PROT_WRITE);
	if (madvise(a, sz, MADV_PAGEOUT)) perror("pageout");
	unsigned char *vec = malloc(sz / pg); mincore(a, sz, vec); for (size_t i = 0; i < sz / pg; i++) out += !(vec[i] & 1);
	printf("%zu kB block, page size %zu: %zu of %zu pages swapped out\n", kb, pg, out, sz / pg); fflush(stdout);
	uint64_t e[2] = {0}; int fd = open("/proc/self/pagemap", O_RDONLY); pread(fd, e, 16, (size_t)a / pg * 8);
	printf("first swap slot %llu, next %llu\n", (unsigned long long)(e[0] >> 5 & 0x3ffffffffffff), (unsigned long long)(e[1] >> 5 & 0x3ffffffffffff)); fflush(stdout);
	pid_t p = fork(); if (!p) { long s = 0; for (size_t i = 0; i < sz; i += pg) s += a[i]; _exit(s == 5 * (long)(sz / pg) ? 0 : 1); }
	for (int i = 0; i < 50; i++) { int st; if (waitpid(p, &st, WNOHANG) == p) { printf("read back: %s\n", st ? "WRONG" : "ok"); return !!st; } usleep(100000); }
	kill(p, 9); waitpid(p, 0, 0); puts("read back: HANGS (killed after 5 s)"); return 2;
}
