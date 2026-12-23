// Known workloads for checking CPU event numbers. Usage: pmubench <mode> [iterations]
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <pthread.h>
#include <sched.h>
#include <sys/prctl.h>
#ifndef PROT_MTE
#define PROT_MTE 0x20
#endif

#define N(x) __attribute__((noinline)) static void x(uint64_t n)
#define R8(s) s s s s s s s s
#define R64(s) R8(R8(s))

N(m_nop)  { while (n--) asm volatile(R64("nop\n")); }
N(m_add)  { asm volatile("1:\n" R8("add x1,x1,#1\nadd x2,x2,#1\nadd x3,x3,#1\nadd x4,x4,#1\nadd x5,x5,#1\nadd x6,x6,#1\nadd x7,x7,#1\nadd x8,x8,#1\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) :: "x1","x2","x3","x4","x5","x6","x7","x8","cc"); }
N(m_dep)  { asm volatile("1:\n" R64("mul x1,x1,x1\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) :: "x1","cc"); }
N(m_simd) { asm volatile("1:\n" R8("fmla v0.4s,v16.4s,v17.4s\nfmla v1.4s,v16.4s,v17.4s\nfmla v2.4s,v16.4s,v17.4s\nfmla v3.4s,v16.4s,v17.4s\nfmla v4.4s,v16.4s,v17.4s\nfmla v5.4s,v16.4s,v17.4s\nfmla v6.4s,v16.4s,v17.4s\nfmla v7.4s,v16.4s,v17.4s\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) :: "v0","v1","v2","v3","v4","v5","v6","v7","cc"); }
N(m_fadd) { asm volatile("1:\n" R64("fadd d0,d16,d17\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) :: "v0","cc"); }

static char buf[1 << 16] __attribute__((aligned(16384)));
N(m_load)  { asm volatile("1:\n" R64("ldr x1,[%1]\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) : "r"(buf) : "x1","cc","memory"); }
N(m_store) { asm volatile("1:\n" R64("str x1,[%1]\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) : "r"(buf) : "x1","cc","memory"); }
N(m_simdld){ asm volatile("1:\n" R64("ldr q1,[%1]\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) : "r"(buf) : "v1","cc","memory"); }
N(m_simdst){ asm volatile("1:\n" R64("str q1,[%1]\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) : "r"(buf) : "v1","cc","memory"); }
N(m_x64)   { asm volatile("1:\n" R64("ldr x1,[%1]\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) : "r"(buf + 60) : "x1","cc","memory"); }
N(m_xpg)   { asm volatile("1:\n" R64("ldr x1,[%1]\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) : "r"(buf + 16384 - 4) : "x1","cc","memory"); }
N(m_dmb)   { asm volatile("1:\n" R64("dmb ish\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) :: "cc","memory"); }
N(m_atom)  { asm volatile("1:\n" R64("ldadd x2,x1,[%1]\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) : "r"(buf) : "x1","x2","cc","memory"); }
N(m_ntld)  { asm volatile("1:\n" R64("ldnp q0,q1,[%1]\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) : "r"(buf) : "v0","v1","cc","memory"); }
N(m_ntst)  { asm volatile("1:\n" R64("stnp q0,q1,[%1]\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) : "r"(buf) : "v0","v1","cc","memory"); }

__attribute__((noinline)) static void leaf(void) { asm volatile(""); }
N(m_call)  { while (n--) { asm volatile(R64("bl %c0\n") :: "i"(leaf) : "x30","cc","memory"); } }
N(m_icall) { void (*f)(void) = leaf; while (n--) { asm volatile(R64("blr %0\n") :: "r"(f) : "x30","cc","memory"); } }
N(m_br)    { while (n--) { void *a; asm volatile(R64("adr %0,9f\nbr %0\n9:\n") : "=&r"(a)); } }
N(m_jump)  { asm volatile("1:\n" R64("b 9f\n9:\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) :: "cc"); }
N(m_cbz)   { asm volatile("1:\n" R64("cbz %0,2f\n") "subs %0,%0,#1\nb.ne 1b\n2:" : "+r"(n) :: "cc"); }

N(m_misp) { // 64 data-dependent branches per iteration, half of them mispredicted
	uint64_t s = 88172645463325252ull, c = 0;
	while (n--) {
		s ^= s << 13; s ^= s >> 7; s ^= s << 17;
		for (int i = 0; i < 64; i++) asm volatile("tbz %1,#0,1f\nadd %0,%0,#1\n1: ror %1,%1,#1\n" : "+r"(c), "+r"(s));
	}
	asm volatile("" :: "r"(c));
}
static void *ring(size_t bytes, size_t step) {
	size_t k = bytes / step; char *m = mmap(0, bytes, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0);
	size_t *p = malloc(k * sizeof *p); for (size_t i = 0; i < k; i++) p[i] = i;
	uint64_t s = 1234567; for (size_t i = k - 1; i; i--) { s = s * 6364136223846793005ull + 1; size_t j = (s >> 33) % i, t = p[i]; p[i] = p[j]; p[j] = t; }
	for (size_t i = 0; i < k; i++) *(void **)(m + p[i] * step + (p[i] * 64) % step) = m + p[(i + 1) % k] * step + (p[(i + 1) % k] * 64) % step;
	void *r = m + p[0] * step + (p[0] * 64) % step; free(p); return r;
}
static void chase(void *p, uint64_t n) { while (n--) asm volatile(R64("ldr %0,[%0]\n") : "+r"(p)); }
N(m_l2)   { chase(ring(1 << 20, 128), n); }
N(m_dram) { chase(ring(1ul << 30, 128), n); }
N(m_tlb)  { chase(ring(1ul << 30, 16384), n); }
N(m_fwd)  { asm volatile("1:\n" R64("str %0,[%1]\nldr x1,[%1]\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) : "r"(buf) : "x1","cc","memory"); }

N(m_icache) { // jump through 32 MiB of code, one branch per 256 bytes, in a shuffled order
	size_t sz = 32 << 20, step = 256, k = sz / step; uint32_t *m = mmap(0, sz, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0);
	size_t *p = malloc(k * sizeof *p); for (size_t i = 0; i < k; i++) p[i] = i;
	uint64_t s = 99; for (size_t i = k - 1; i; i--) { s = s * 6364136223846793005ull + 1; size_t j = 1 + (s >> 33) % i, t = p[i]; if (j > i) j = i; p[i] = p[j]; p[j] = t; }
	for (size_t i = 0; i < k; i++) { uint32_t *a = m + p[i] * step / 4; if (i == k - 1) { *a = 0xd65f03c0; break; } uint32_t *b = m + p[i + 1] * step / 4; *a = 0x14000000 | ((uint32_t)(b - a) & 0x3ffffff); }
	__builtin___clear_cache((char *)m, (char *)m + sz); mprotect(m, sz, PROT_READ|PROT_EXEC); void (*f)(void) = (void *)m; while (n--) f();
}
N(m_syscall) { while (n--) asm volatile(R64("mov x8,#172\nsvc #0\n") ::: "x0","x8","memory"); }
__attribute__((target("+sme"))) N(m_sme) { while (n--) asm volatile(".arch_extension sme\nsmstart\nptrue p0.s\nptrue p1.s\n" R64("fmopa za0.s,p0/m,p1/m,z0.s,z1.s\n") "smstop\n" ::: "z0","z1","p0","p1","memory","v0","v1","v2","v3","v4","v5","v6","v7","v8","v9","v10","v11","v12","v13","v14","v15","v16","v17","v18","v19","v20","v21","v22","v23","v24","v25","v26","v27","v28","v29","v30","v31"); }
__attribute__((target("+sme"))) N(m_smeld) { static char b[65536] __attribute__((aligned(16384))); while (n--) asm volatile(".arch_extension sme\nsmstart sm\nptrue p0.b\n" R8("ld1b z0.b,p0/z,[%0]\nst1b z0.b,p0,[%0,#1,mul vl]\n") "smstop sm\n" :: "r"(b) : "p0","memory","v0","v1","v2","v3","v4","v5","v6","v7","v8","v9","v10","v11","v12","v13","v14","v15","v16","v17","v18","v19","v20","v21","v22","v23","v24","v25","v26","v27","v28","v29","v30","v31"); }

N(m_excl) { asm volatile("1:\n" R64("ldxr x1,[%1]\nadd x1,x1,#1\nstxr w2,x1,[%1]\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) : "r"(buf) : "x1","x2","cc","memory"); }
N(m_cas)  { asm volatile("1:\n" R64("casal x1,x1,[%1]\n") "subs %0,%0,#1\nb.ne 1b" : "+r"(n) : "r"(buf) : "x1","cc","memory"); }
N(m_tlbsmall) { size_t b = 1ul << 30; char *m = mmap(0, b, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0); madvise(m, b, MADV_NOHUGEPAGE);
	size_t k = b / 16384, i = 0; for (size_t j = 0; j < k; j++) m[j * 16384 + (j * 64) % 16384] = 1;
	uint64_t x = 0; while (n--) for (int r = 0; r < 64; r++) { i = (i * 5 + 12345 + x) % k; x = m[i * 16384 + (i * 64) % 16384] & 2; } asm volatile("" :: "r"(x)); }
// Another core writes the line that this one reads. PEER picks its CPU.
static volatile int stop; static volatile uint64_t line[16] __attribute__((aligned(128)));
static void *writer(void *a) { cpu_set_t s; CPU_ZERO(&s); CPU_SET(atoi(getenv("PEER")), &s); sched_setaffinity(0, sizeof s, &s); while (!stop) { line[0]++; asm volatile(R8("isb\n")); } return a; }
N(m_share) { pthread_t th; pthread_create(&th, 0, writer, 0); while (n--) for (int i = 0; i < 64; i++) { (void)line[0]; asm volatile(R8("isb\n")); } stop = 1; pthread_join(th, 0); }
static uint64_t rnd(uint64_t *s) { *s ^= *s << 13; *s ^= *s >> 7; *s ^= *s << 17; return *s; }
#define F(i) __attribute__((noinline)) static void f##i(void) { asm volatile("nop //" #i); }
F(0) F(1) F(2) F(3) F(4) F(5) F(6) F(7)
N(m_indcall) { void (*f[8])(void) = { f0,f1,f2,f3,f4,f5,f6,f7 }; uint64_t s = 88172645463325252ull; while (n--) for (int i = 0; i < 64; i++) f[rnd(&s) >> 61](); }
N(m_indbr) { uint64_t s = 88172645463325252ull; while (n--) for (int i = 0; i < 64; i++) { uint64_t o = rnd(&s) >> 61, a; asm volatile("adr %0,1f\nadd %0,%0,%1,lsl #3\nbr %0\n1:\n" R8("nop\nb 2f\n") "2:\n" : "=&r"(a) : "r"(o) : "memory"); } }
N(m_ret)  { while (n--) asm volatile(R64("adr x30,1f\nret\n1:\n") ::: "x30","memory"); }
N(m_order) { // the address of the store comes late, the load behind it runs first
	uint64_t *b = (void *)buf, s = 88172645463325252ull; while (n--) for (int i = 0; i < 64; i++) { uint64_t o = rnd(&s) & 7, a = o * 8, v; asm volatile("mov x3,#3\n" "mul %1,%1,x3\nudiv %1,%1,x3\nmul %1,%1,x3\nudiv %1,%1,x3\n" "str %3,[%2,%1]\nldr %0,[%2]\n" : "=&r"(v), "+r"(a) : "r"(b), "r"(s) : "x3","memory"); } }
N(m_mte)  { prctl(PR_SET_TAGGED_ADDR_CTRL, PR_TAGGED_ADDR_ENABLE | PR_MTE_TCF_SYNC | (0xfffe << PR_MTE_TAG_SHIFT), 0, 0, 0);
	char *m = mmap(0, 1 << 20, PROT_READ | PROT_WRITE | PROT_MTE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0); if (m == MAP_FAILED) { perror("PROT_MTE"); exit(1); }
	while (n--) asm volatile(R8(R8("ldr x1,[%0]\n") R8("str x1,[%0,#64]\n")) :: "r"(m) : "x1","memory"); }
#define V "v0","v1","v2","v3","v4","v5","v6","v7","v8","v9","v10","v11","v12","v13","v14","v15","v16","v17","v18","v19","v20","v21","v22","v23","v24","v25","v26","v27","v28","v29","v30","v31"
#define SME(name, body, ...) N(name) { static char b[65536] __attribute__((aligned(16384))); while (n--) asm volatile(".arch_extension sme2\n" body :: "r"(b) : "p0","p8","x1","x2","memory",V); }
SME(m_sment,  "smstart sm\nptrue p0.b\n" R8("ldnt1b z0.b,p0/z,[%0]\nstnt1b z0.b,p0,[%0,#1,mul vl]\n") "smstop sm\n")
SME(m_smexpg, "smstart sm\nptrue p0.b\nmov x1,#16352\nadd x1,x1,%0\n" R8("ld1b z0.b,p0/z,[x1]\n") "smstop sm\n")
SME(m_smepred,"smstart sm\npfalse p0.b\n" R8("ld1b z0.b,p0/z,[%0]\nst1b z0.b,p0,[%0]\n") "smstop sm\n")
SME(m_smefp,  "smstart sm\n" R64("fadd d0,d1,d2\n") "smstop sm\n")
SME(m_smereg, "smstart sm\n" R8("fadd d0,d0,d1\nfmov x1,d0\nfmov d1,x1\n") "smstop sm\n")
SME(m_smemem, "smstart sm\nptrue p0.b\n" R8("st1b z0.b,p0,[%0]\nldr x1,[%0]\nstr x1,[%0,#8]\ndmb ish\nld1b z0.b,p0/z,[%0]\n") "smstop sm\n")
SME(m_smeza,  "smstart za\n" R64("nop\n") R64("nop\n") "smstop za\n")

N(m_x2k) { prctl(PR_SET_TAGGED_ADDR_CTRL, PR_TAGGED_ADDR_ENABLE | PR_MTE_TCF_SYNC | (0xfffe << PR_MTE_TAG_SHIFT), 0, 0, 0);
	char *m = mmap(0, 1 << 20, PROT_READ | PROT_WRITE | PROT_MTE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0); if (m == MAP_FAILED) exit(1);
	while (n--) asm volatile(R64("ldr x1,[%0]\n") :: "r"(m + 2048 - 4) : "x1","memory"); }
N(m_mtebig) { prctl(PR_SET_TAGGED_ADDR_CTRL, PR_TAGGED_ADDR_ENABLE | PR_MTE_TCF_SYNC | (0xfffe << PR_MTE_TAG_SHIFT), 0, 0, 0);
	size_t b = 256ul << 20; char *m = mmap(0, b, PROT_READ | PROT_WRITE | PROT_MTE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0); if (m == MAP_FAILED) exit(1);
	memset(m, 1, b); uint64_t s = 88172645463325252ull; while (n--) for (int i = 0; i < 64; i++) m[rnd(&s) % b] = i; }
static void *contender(void *a) { cpu_set_t s; CPU_ZERO(&s); CPU_SET(atoi(getenv("PEER")), &s); sched_setaffinity(0, sizeof s, &s); while (!stop) asm volatile(R8("ldxr x1,[%0]\nadd x1,x1,#1\nstxr w2,x1,[%0]\n") :: "r"(line) : "x1","x2","memory"); return a; }
N(m_contend) { pthread_t th; pthread_create(&th, 0, contender, 0); while (n--) asm volatile(R64("ldxr x1,[%0]\nadd x1,x1,#1\nstxr w2,x1,[%0]\n") :: "r"(line) : "x1","x2","memory"); stop = 1; pthread_join(th, 0); }
N(m_itlb) { size_t sz = 256ul << 20, step = 16384, k = sz / step; uint32_t *m = mmap(0, sz, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0); madvise(m, sz, MADV_NOHUGEPAGE);
	size_t *p = malloc(k * sizeof *p); for (size_t i = 0; i < k; i++) p[i] = i;
	uint64_t s = 99; for (size_t i = k - 1; i > 1; i--) { size_t j = 1 + rnd(&s) % i, t = p[i]; p[i] = p[j]; p[j] = t; }
	#define AT(i) (m + p[i] * step / 4 + (p[i] % 256) * 16)
	for (size_t i = 0; i < k; i++) *AT(i) = i == k - 1 ? 0xd65f03c0 : 0x14000000 | ((uint32_t)(AT(i + 1) - AT(i)) & 0x3ffffff);
	__builtin___clear_cache((char *)m, (char *)m + sz); mprotect(m, sz, PROT_READ|PROT_EXEC); void (*f)(void) = (void *)AT(0); while (n--) f(); }

#define M(x) { #x, m_##x }
static const struct { const char *n; void (*f)(uint64_t); } t[] = { M(nop),M(add),M(dep),M(simd),M(fadd),M(load),M(store),M(simdld),M(simdst),M(x64),M(xpg),M(dmb),M(atom),M(ntld),M(ntst),M(call),M(icall),M(br),M(jump),M(cbz),M(misp),M(l2),M(dram),M(tlb),M(fwd),M(icache),M(syscall),M(sme),M(smeld),M(excl),M(cas),M(tlbsmall),M(share),M(indcall),M(indbr),M(ret),M(order),M(mte),M(sment),M(smexpg),M(smepred),M(smefp),M(smereg),M(smemem),M(smeza),M(x2k),M(mtebig),M(contend),M(itlb) };
int main(int c, char **v) {
	for (size_t i = 0; c > 1 && i < sizeof t / sizeof *t; i++) if (!strcmp(t[i].n, v[1])) { memset(buf, 0, sizeof buf); t[i].f(c > 2 ? strtoull(v[2], 0, 0) : 1000000); return 0; }
	for (size_t i = 0; i < sizeof t / sizeof *t; i++) puts(t[i].n); return 1;
}
