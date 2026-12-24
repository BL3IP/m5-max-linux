/*
 * What an x86-64 Linux program may expect from its memory calls.
 * Every line prints "ok", or "WRONG" and what happened instead.  On real x86-64 Linux all are ok.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ipc.h>
#include <sys/mman.h>
#include <sys/shm.h>
#include <sys/wait.h>
#include <unistd.h>

#define P 4096UL
#define LIMIT (1UL << 47)
#define ANON (MAP_PRIVATE | MAP_ANONYMOUS)
#define RW (PROT_READ | PROT_WRITE)

static int wrong;
static sigjmp_buf back;
static volatile int got;

static void res(const char *name, int ok, const char *fmt, ...)
{
	va_list a;

	printf("%-5s %s", ok ? "ok" : "WRONG", name);
	if (!ok) {
		va_start(a, fmt);
		printf(": ");
		vprintf(fmt, a);
		va_end(a);
		wrong++;
	}
	printf("\n");
	fflush(stdout);
}

static void on_signal(int s) { got = s; siglongjmp(back, 1); }
/* 0, or the signal that the access raised */
static int touch(volatile char *p, int write)
{
	got = 0;
	if (!sigsetjmp(back, 1)) {
		if (write)
			*p = *p + 1;
		else
			(void)*p;
	}
	return got;
}
static int file(size_t len, char seed)
{
	int fd = memfd_create("f", 0);
	char *b = malloc(len);

	for (size_t i = 0; i < len; i++)
		b[i] = seed + i / P;
	if (write(fd, b, len) != (ssize_t)len)
		exit(2);
	free(b);
	return fd;
}

static void past_end(void)
{
	int fd = file(20000, 'a'); /* 4 whole pages and a part of the fifth */
	char *w = mmap(0, 40 * P, PROT_READ, MAP_PRIVATE, fd, 0), *q;
	int bad = 0;

	q = mmap(w + 8 * P, P, RW, MAP_PRIVATE | MAP_FIXED, fd, 4 * P);
	res("a piece of a file, mapped behind the end of the file's first map", q != MAP_FAILED && *q == 'e', "%s", q == MAP_FAILED ? strerror(errno) : "wrong data");
	q = mmap(w + 13 * P, 2 * P, RW, ANON | MAP_FIXED, -1, 0);
	res("anonymous memory there", q != MAP_FAILED && !touch(q, 1) && !touch(q + P, 1), "%s", q == MAP_FAILED ? strerror(errno) : "signal");
	for (int i = 0; i < 5; i++)
		bad += w[i * P] != 'a' + i;
	res("the first map keeps its data", !bad, "%d pages differ", bad);
	res("a read behind the end of the file gives SIGBUS", touch(w + 30 * P, 0) == SIGBUS, "signal %d", got);
	munmap(w, 40 * P);
	w = mmap(0, 40 * P, PROT_READ, MAP_SHARED, fd, 0);
	q = mmap(w + 9 * P, P, RW, ANON | MAP_FIXED, -1, 0);
	res("anonymous memory behind the end of a shared map", q != MAP_FAILED && !touch(q, 1), "%s", q == MAP_FAILED ? strerror(errno) : "signal");
	munmap(w, 40 * P);
	/* the file grows later: a private map shows the new pages */
	w = mmap(0, 40 * P, PROT_READ, MAP_PRIVATE, fd, 0);
	if (ftruncate(fd, 40 * P) || pwrite(fd, "Z", 1, 20 * P) != 1)
		exit(2);
	res("pages that a file gets later appear in the map", !touch(w + 20 * P, 0) && w[20 * P] == 'Z', got ? "signal %d" : "old data", got);
	munmap(w, 40 * P);
	close(fd);
}

static int low(void *p, size_t len) { return p != MAP_FAILED && (uintptr_t)p + len <= LIMIT; }
static void addresses(void)
{
	size_t mb = 1 << 20;
	char *a = mmap(0, mb, RW, ANON, -1, 0), *b, *c;

	res("mmap(NULL) stays below 2^47", low(a, mb), "%p", a);
	b = mmap(a, mb, RW, ANON, -1, 0);
	res("... with a hint that is taken", low(b, mb), "%p", b);
	b = mmap(0, 64UL << 30, PROT_NONE, ANON | MAP_NORESERVE, -1, 0);
	res("... for 64 GB", low(b, 64UL << 30), "%p", b);
	munmap(b, 64UL << 30);
	b = mmap((void *)0x200000000000, 1UL << 40, PROT_NONE, ANON | MAP_NORESERVE, -1, 0);
	res("... for 1 TB with a free hint, at the hint", b == (void *)0x200000000000, "%p", b);
	munmap(b, 1UL << 40);
	b = mmap(0, 2 * P, RW, ANON, -1, 0);
	b[P] = 7;
	c = mremap(b, 2 * P, 64 * mb, MREMAP_MAYMOVE);
	res("mremap that moves stays below 2^47 and keeps the data", low(c, 64 * mb) && c[P] == 7, "%p", c);
	b = mmap(0, mb, RW, ANON | MAP_32BIT, -1, 0);
	res("MAP_32BIT stays below 2^31", b != MAP_FAILED && (uintptr_t)b < 1UL << 31, "%p", b);
	int id = shmget(IPC_PRIVATE, 4 * P, IPC_CREAT | 0600);
	b = shmat(id, 0, 0);
	shmctl(id, IPC_RMID, 0);
	res("shmat stays below 2^47", low(b, 4 * P), "%p", b);
	res("the stack stays below 2^47", low(&mb, 8), "%p", &mb);
	b = malloc(100);
	res("the heap stays below 2^47", low(b, 100), "%p", b);
	b = mmap((void *)LIMIT, mb, RW, ANON | MAP_FIXED, -1, 0);
	res("MAP_FIXED at 2^47 is refused", b == MAP_FAILED, "%p", b);
	/* used space comes back */
	int bad = 0;
	for (int i = 0; i < 3000 && !bad; i++) {
		b = mmap(0, 64UL << 30, PROT_NONE, ANON | MAP_NORESERVE, -1, 0);
		bad = !low(b, 64UL << 30) ? i + 1 : 0;
		if (b != MAP_FAILED)
			munmap(b, 64UL << 30);
	}
	res("3000 times 64 GB mapped and given back", !bad, "round %d gave %p", bad, b);
}

static void dontneed(void)
{
	char *a = mmap(0, 16 * P, RW, ANON, -1, 0);
	int bad = 0;

	memset(a, 5, 16 * P);
	madvise(a, 16 * P, MADV_DONTNEED);
	for (int i = 0; i < 16; i++)
		bad += a[i * P] != 0;
	res("MADV_DONTNEED empties the pages", !bad, "%d of 16 pages keep the old data", bad);
	memset(a, 5, 16 * P);
	madvise(a + 5 * P, P, MADV_DONTNEED);
	res("... a single page, and only that one", !a[5 * P] && a[4 * P] == 5 && a[6 * P] == 5, "page %d, neighbours %d %d", a[5 * P], a[4 * P], a[6 * P]);
	a = mmap(a, 16 * P, RW, ANON | MAP_FIXED, -1, 0);
	memset(a, 5, 16 * P);
	madvise(a, 16 * P, MADV_DONTNEED);
	res("... after MAP_FIXED", !a[0] && !a[15 * P], "old data");
	munmap(a, 16 * P);
}

static void protection(void)
{
	char *a = mmap(0, 16 * P, RW, ANON, -1, 0);

	memset(a, 1, 16 * P);
	mprotect(a + 5 * P, P, PROT_NONE);
	res("a guard page of 4 KB gives SIGSEGV", touch(a + 5 * P, 0) == SIGSEGV, "no signal");
	res("... and its neighbours don't", !touch(a + 4 * P, 1) && !touch(a + 6 * P, 1), "signal %d", got);
	mprotect(a + 9 * P, P, PROT_READ);
	res("a write to a read-only page of 4 KB gives SIGSEGV", touch(a + 9 * P, 1) == SIGSEGV, "no signal");
	munmap(a + 13 * P, P);
	res("an unmapped page of 4 KB gives SIGSEGV", touch(a + 13 * P, 0) == SIGSEGV, "no signal");
	char *q = mmap(a + 13 * P, P, RW, ANON | MAP_FIXED_NOREPLACE, -1, 0);
	res("... and can be mapped again, empty", q == a + 13 * P && !*q, "%p", q);
	munmap(a, 16 * P);
}

static void shared_file(void)
{
	int fd = file(16 * P, 'a');
	char *w = mmap(0, 16 * P, RW, MAP_SHARED, fd, 0), *q, c = 0;

	w[5 * P] = '!';
	res("a write to a shared map reaches the file", pread(fd, &c, 1, 5 * P) == 1 && c == '!', "%d", c);
	q = mmap(0, P, RW, MAP_SHARED, fd, 5 * P);
	res("a shared map at a file offset of 5 pages", q != MAP_FAILED && *q == '!', "%s", q == MAP_FAILED ? strerror(errno) : "wrong data");
	char *z = mmap(0, 16 * P, PROT_NONE, ANON, -1, 0);
	q = mmap(z + 2 * P, P, RW, MAP_SHARED | MAP_FIXED, fd, 5 * P);
	res("... placed with MAP_FIXED at page 2 of a reservation", q != MAP_FAILED && *q == '!', "%s", q == MAP_FAILED ? strerror(errno) : "wrong data");
	close(fd);
}

static void code(void)
{
	/* mov eax, N; ret */
	unsigned char f[] = { 0xb8, 0, 0, 0, 0, 0xc3 };
	char *a = mmap(0, 4 * P, RW, ANON, -1, 0);
	int bad = 0;

	for (int i = 0; i < 2000; i++) {
		char *pg = a + (i & 3) * P;

		mprotect(pg, P, RW);
		memcpy(f + 1, &i, 4);
		memcpy(pg, f, sizeof(f));
		mprotect(pg, P, PROT_READ | PROT_EXEC);
		bad += ((int (*)(void))pg)() != i;
	}
	res("code rewritten 2000 times in 4 pages (as a JIT does)", !bad, "%d wrong results", bad);
}

static void *worker(void *arg)
{
	unsigned s = (uintptr_t)arg;
	long bad = 0;

	for (int i = 0; i < 4000; i++) {
		size_t n = 1 + rand_r(&s) % 40, k = rand_r(&s) % n;
		char *a = mmap(0, n * P, RW, ANON, -1, 0);

		if (!low(a, n * P)) {
			bad++;
			continue;
		}
		for (size_t j = 0; j < n; j++) {
			bad += a[j * P] != 0;
			a[j * P] = (char)(1 + (uintptr_t)arg);
		}
		munmap(a + k * P, P);
		for (size_t j = 0; j < n; j++)
			bad += j != k && a[j * P] != (char)(1 + (uintptr_t)arg);
		/* not the hole: another thread may have it by now */
		if (k)
			munmap(a, k * P);
		if (k + 1 < n)
			munmap(a + (k + 1) * P, (n - k - 1) * P);
	}
	return (void *)bad;
}
static void threads(void)
{
	pthread_t t[8];
	long bad = 0;
	void *r;

	for (long i = 0; i < 8; i++)
		pthread_create(t + i, 0, worker, (void *)i);
	for (int i = 0; i < 8; i++) {
		pthread_join(t[i], &r);
		bad += (long)r;
	}
	res("8 threads that map and unmap 32000 times", !bad, "%ld wrong bytes or addresses", bad);
}

static void maps(void)
{
	char *a = mmap(0, 3 * P, PROT_READ, ANON, -1, 0), line[512];
	FILE *f = fopen("/proc/self/maps", "r");
	unsigned long s, e;
	int found = 0, high = 0;

	if (!f) {
		printf("skip  /proc/self/maps: no /proc\n");
		return;
	}
	while (fgets(line, sizeof(line), f)) {
		char p[8];

		if (sscanf(line, "%lx-%lx %7s", &s, &e, p) != 3)
			continue;
		found |= s <= (uintptr_t)a && e >= (uintptr_t)a + 3 * P;
		high |= s >= LIMIT && !strstr(line, "vsyscall");
	}
	fclose(f);
	res("/proc/self/maps shows the map and nothing above 2^47", found && !high, "found %d, high %d", found, high);
}

static void forked(void)
{
	char *a = mmap(0, 8 * P, RW, ANON, -1, 0);
	int st;

	a[P] = 1;
	if (!fork()) {
		a[P] = 2;
		_exit(a[P] != 2);
	}
	wait(&st);
	res("fork: the child's write stays in the child", !st && a[P] == 1, "status %d, %d", st, a[P]);
	char *h = sbrk(0);
	res("the heap grows by 1 MB", sbrk(1 << 20) == h && !touch(h + 1000, 1), "%s", strerror(errno));
}

int main(int argc, char **argv)
{
	static const struct { const char *name; void (*run)(void); } t[] = {
		{ "past_end", past_end }, { "addresses", addresses }, { "dontneed", dontneed }, { "protection", protection },
		{ "shared_file", shared_file }, { "code", code }, { "maps", maps }, { "forked", forked }, { "threads", threads },
	};
	struct sigaction sa = { .sa_handler = on_signal, .sa_flags = SA_NODEFER };

	sigaction(SIGSEGV, &sa, 0);
	sigaction(SIGBUS, &sa, 0);
	if (argc < 2)
		printf("page size %ld\n", sysconf(_SC_PAGESIZE));
	/* memtest [GROUP]: one group alone, so that a crash hides nothing else */
	for (size_t i = 0; i < sizeof(t) / sizeof(*t); i++)
		if (argc < 2 || !strcmp(argv[1], t[i].name))
			t[i].run();
	if (argc < 2)
		printf("%d wrong\n", wrong);
	return wrong != 0;
}
