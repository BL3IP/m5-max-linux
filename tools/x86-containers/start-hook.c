/*
 * Runs in front of qemu-user's own start code, in a copy of the distribution's static binary.
 *
 * x86 programs count on two things that QEMU 11 doesn't give them on a Mac:
 * - Pages of 4 KB.  The kernel gives a process 16 KB pages unless it asks for others before an
 *   exec.  So ask, and exec this file once more.  The setting is inherited, but the kernel drops
 *   it when SELinux moves a process into a container; that is why it has to happen in here.
 * - Addresses below 2^47.  The host hands out the highest free ones, just below 2^48.  With a
 *   guest base of 2^47 (QEMU's own option -B) those are just below 2^47 for the program.
 *   Without a limit for the stack the host starts from the bottom instead, which would break
 *   that; the kernel decides it in exec too, so exec with a limit and take it away afterwards.
 *
 * No C library: QEMU's own is not set up yet.  One flat block of code, no relocations.
 */
#include <asm/unistd.h>
#include <linux/auxvec.h>
#include <linux/resource.h>

#define PAGE_4K 4096UL
#define SET_EXEC_PAGE_SIZE 0x41555001 /* Aurora's private prctls, <linux/prctl.h> */
#define SET_DEFAULT_PAGE_SIZE 0x41555003
#define GET_DEFAULT_PAGE_SIZE 0x41555004
#define PR_SET_NAME 15
#define STACK_FOR_EXEC (8UL << 20)

#ifndef GUEST_BASE
#error "GUEST_BASE: the text for -B, or an empty text"
#endif

static long sys(long n, long a, long b, long c, long d, long e)
{
	register long x8 asm("x8") = n;
	register long x0 asm("x0") = a;
	register long x1 asm("x1") = b;
	register long x2 asm("x2") = c;
	register long x3 asm("x3") = d;
	register long x4 asm("x4") = e;

	asm volatile("svc 0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2), "r"(x3), "r"(x4) : "memory");
	return x0;
}

static int same(const char *a, const char *b)
{
	while (*a && *a == *b)
		a++, b++;
	return *a == *b;
}

/* The kernel names the process after the file of the second exec, "exe".  Give the name back. */
static void restore_name(const char *path)
{
	const char *name = path;

	for (; *path; path++)
		if (*path == '/')
			name = path + 1;
	sys(__NR_prctl, PR_SET_NAME, (long)name, 0, 0, 0);
}

/* sp is what the kernel left: argc, the arguments, 0, the environment, 0, the auxiliary vector.
 * Returns the stack for QEMU's own start code. */
__attribute__((used)) static unsigned long *hook(unsigned long *sp)
{
	static const char again[] = "qemu-x86", again_unlimited[] = "qemu-x86-unlimited-stack";
	char **argv = (char **)(sp + 1), **envp = argv + sp[0] + 1, **e = envp;
	unsigned long page = 0, secure = 0;
	struct rlimit stack = { 0, 0 };
	int from_bottom; /* the host places this process's memory from the bottom up */

	while (*e)
		e++;
	for (unsigned long *a = (unsigned long *)(e + 1); a[0] != AT_NULL; a += 2) {
		if (a[0] == AT_PAGESZ)
			page = a[1];
		if (a[0] == AT_SECURE)
			secure = a[1];
	}
	if (sp[0] < 1)
		return sp;
	sys(__NR_prlimit64, 0, RLIMIT_STACK, 0, (long)&stack, 0);
	from_bottom = stack.rlim_cur == RLIM_INFINITY;

	if (same(argv[0], again) || same(argv[0], again_unlimited)) {
		if (same(argv[0], again_unlimited)) {
			stack.rlim_cur = RLIM_INFINITY;
			sys(__NR_prlimit64, 0, RLIMIT_STACK, (long)&stack, 0, 0);
		}
		if (sp[0] > 1)
			restore_name(argv[1]);
	} else if (!secure) {
		/* 4 KB already set, but not in use: somebody wants the larger pages here */
		long set = sys(__NR_prctl, GET_DEFAULT_PAGE_SIZE, 0, 0, 0, 0);
		int pages = page != PAGE_4K && set >= 0 && set != (long)PAGE_4K;
		int layout = GUEST_BASE[0] && from_bottom;

		if (pages)
			pages = !sys(__NR_prctl, SET_DEFAULT_PAGE_SIZE, PAGE_4K, 0, 0, 0);
		if (pages || layout) {
			char *old = argv[0];
			struct rlimit limited = { STACK_FOR_EXEC, stack.rlim_max };

			argv[0] = (char *)(layout ? again_unlimited : again);
			if (layout)
				sys(__NR_prlimit64, 0, RLIMIT_STACK, (long)&limited, 0, 0);
			sys(__NR_execve, (long)"/proc/self/exe", (long)argv, (long)envp, 0, 0);
			/* no /proc: go on as the distribution's QEMU would */
			argv[0] = old;
			if (layout)
				sys(__NR_prlimit64, 0, RLIMIT_STACK, (long)&stack, 0, 0);
			if (pages)
				sys(__NR_prctl, SET_DEFAULT_PAGE_SIZE, set, 0, 0, 0);
		}
	}
	if (GUEST_BASE[0] && !from_bottom) {
		/* "-B", value between argv[0] and argv[1]: argc and argv[0] move down two places */
		unsigned long argc = sp[0], name = sp[1];

		sp -= 2;
		sp[0] = argc + 2;
		sp[1] = name;
		sp[2] = (unsigned long)"-B";
		sp[3] = (unsigned long)GUEST_BASE;
	}
	return sp;
}

/* The first 8 bytes: distance to QEMU's own entry, filled in by add-start-hook. */
asm(".pushsection .start,\"ax\"\n"
    ".globl start\n"
    "to_qemu: .quad 0\n"
    "start:\n"
    "	bti jc\n"
    "	mov x19, x0\n"
    "	mov x0, sp\n"
    "	sub sp, sp, #32\n" /* room for the two new entries */
    "	bl hook\n"
    "	mov sp, x0\n"
    "	adr x16, to_qemu\n"
    "	ldr x17, [x16]\n"
    "	add x16, x16, x17\n"
    "	mov x0, x19\n"
    "	mov x29, xzr\n"
    "	mov x30, xzr\n"
    "	br x16\n"
    ".popsection\n");
