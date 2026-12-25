/* SPDX-License-Identifier: GPL-2.0 */
/*
 * scx_m5: a small sched_ext scheduler for Macs with two kinds of cores.
 *
 * - A thread that called the GPU or a video engine in the last 100 ms is a
 *   media thread. It runs on the fast cores, in turn on those that are idle, never on one
 *   that is much warmer than the others.
 * - If no fast core is idle, it takes one from other work, chosen the same way.
 * - A kernel thread that wakes up runs at once: drivers finish their jobs there.
 * - Everything else runs wherever a core is idle, by weighted virtual time.
 *
 * Temperatures and counters are in a BPF arena that the program maps too.
 */
#include <scx/common.bpf.h>
#include <scx/bpf_arena_common.bpf.h>
#include "scx_m5.h"

char _license[] SEC("license") = "GPL";

#define MEDIA_NS (100ULL * 1000 * 1000)
#define SIMILAR_TEMP 8000		/* 1/1000 C */
#define KERNEL_THREAD 0x00200000	/* PF_KTHREAD */
#define DSQ_MEDIA 0
#define DSQ_OTHER 1

const volatile __u32 fast_first = 12, fast_nr = 6;

struct {
	__uint(type, BPF_MAP_TYPE_ARENA);
	__uint(map_flags, BPF_F_MMAPABLE);
	__uint(max_entries, 16);
} arena SEC(".maps");

/* Until when a thread counts as a media thread. */
struct {
	__uint(type, BPF_MAP_TYPE_TASK_STORAGE);
	__uint(map_flags, BPF_F_NO_PREALLOC);
	__type(key, int);
	__type(value, __u64);
} media_until SEC(".maps");

struct m5_shared __arena *shared;
static __u64 vtime_now;
UEI_DEFINE(uei);

static __always_inline void mark_current(void)
{
	__u64 *until = bpf_task_storage_get(&media_until, bpf_get_current_task_btf(), 0,
					    BPF_LOCAL_STORAGE_GET_F_CREATE);

	if (until)
		*until = bpf_ktime_get_ns() + MEDIA_NS;
}

SEC("fentry/drm_ioctl")
int BPF_PROG(gpu_call)
{
	mark_current();
	return 0;
}

SEC("fentry/video_ioctl2")
int BPF_PROG(video_call)
{
	mark_current();
	return 0;
}

static __always_inline bool is_media(struct task_struct *p)
{
	__u64 *until = bpf_task_storage_get(&media_until, p, 0, 0);

	return until && time_before(bpf_ktime_get_ns(), *until);
}

static __always_inline bool is_fast(s32 cpu)
{
	return cpu >= (s32)fast_first && cpu < (s32)(fast_first + fast_nr);
}

static __always_inline struct m5_cpu __arena *cpu_state(s32 cpu)
{
	return shared && cpu >= 0 && cpu < M5_MAX_CPUS ? &shared->cpu[cpu] : NULL;
}

/* A fast core without a media thread, where p may run and which is in the mask; both can be NULL. */
static __always_inline bool usable(s32 cpu, const struct task_struct *p, const struct cpumask *mask)
{
	struct m5_cpu __arena *state = cpu_state(cpu);

	return state && !state->media_now && (!mask || bpf_cpumask_test_cpu(cpu, mask)) &&
	       (!p || bpf_cpumask_test_cpu(cpu, p->cpus_ptr));
}

/*
 * The usable fast core that rested longest, of those not much warmer than the
 * coolest one; -1 if there is none. The sensors change only about once a second,
 * so going by temperature alone would heat one core after the other.
 */
static __always_inline s32 pick_fast_core(const struct task_struct *p, const struct cpumask *mask)
{
	__u64 oldest = ~0ULL;
	__u32 coolest = ~0U, i;
	s32 best = -1;

	bpf_for(i, 0, fast_nr) {
		struct m5_cpu __arena *state = cpu_state(fast_first + i);

		if (state && usable(fast_first + i, p, mask) && state->temp < coolest)
			coolest = state->temp;
	}
	bpf_for(i, 0, fast_nr) {
		struct m5_cpu __arena *state = cpu_state(fast_first + i);

		if (state && usable(fast_first + i, p, mask) && state->temp <= coolest + SIMILAR_TEMP &&
		    state->since < oldest) {
			oldest = state->since;
			best = fast_first + i;
		}
	}
	return best;
}

s32 BPF_STRUCT_OPS(m5_select_cpu, struct task_struct *p, s32 prev_cpu, u64 wake_flags)
{
	bool is_idle = false;
	s32 cpu;

	if (is_media(p)) {
		const struct cpumask *idle = scx_bpf_get_idle_cpumask();

		cpu = pick_fast_core(p, idle);
		scx_bpf_put_idle_cpumask(idle);
		if (cpu < 0)
			return prev_cpu;	/* m5_enqueue() takes one from other work */
		if (scx_bpf_test_and_clear_cpu_idle(cpu)) {
			scx_bpf_dsq_insert(p, SCX_DSQ_LOCAL, SCX_SLICE_DFL, 0);
			return cpu;
		}
	}

	cpu = scx_bpf_select_cpu_dfl(p, prev_cpu, wake_flags, &is_idle);
	if (is_idle)
		scx_bpf_dsq_insert(p, SCX_DSQ_LOCAL, SCX_SLICE_DFL, 0);
	return cpu;
}

void BPF_STRUCT_OPS(m5_enqueue, struct task_struct *p, u64 enq_flags)
{
	s32 here = scx_bpf_task_cpu(p), cpu = -1;
	__u64 vtime = p->scx.dsq_vtime, used;
	struct m5_cpu __arena *state = cpu_state(here);
	bool media = is_media(p);

	if (media && state && is_fast(here) && !(enq_flags & SCX_ENQ_WAKEUP)) {
		/* A kernel thread interrupted it, which takes microseconds: go on here. */
		used = bpf_ktime_get_ns() - state->since;
		if (used < SCX_SLICE_DFL) {
			state->media_now = 1;
			scx_bpf_dsq_insert(p, SCX_DSQ_LOCAL, SCX_SLICE_DFL - used, enq_flags);
			return;
		}
	}

	if (media && !is_migration_disabled(p))
		cpu = pick_fast_core(p, NULL);
	state = cpu_state(cpu);
	if (state) {
		/* Until the thread runs there, no other one may choose this core. */
		state->media_now = 1;
		state->taken++;
		scx_bpf_dsq_insert(p, SCX_DSQ_LOCAL_ON | cpu, SCX_SLICE_DFL, enq_flags | SCX_ENQ_PREEMPT);
		return;
	}

	/* Only on waking up: one that computes for longer queues like all others. */
	if ((p->flags & KERNEL_THREAD) && (enq_flags & SCX_ENQ_WAKEUP)) {
		scx_bpf_dsq_insert(p, SCX_DSQ_LOCAL, SCX_SLICE_DFL, enq_flags | SCX_ENQ_PREEMPT);
		return;
	}

	/* A thread that slept long may be at most one slice ahead of the others. */
	if (time_before(vtime, vtime_now - SCX_SLICE_DFL))
		vtime = vtime_now - SCX_SLICE_DFL;
	scx_bpf_dsq_insert_vtime(p, media ? DSQ_MEDIA : DSQ_OTHER, SCX_SLICE_DFL, vtime, enq_flags);
}

void BPF_STRUCT_OPS(m5_dispatch, s32 cpu, struct task_struct *prev)
{
	struct m5_cpu __arena *state = cpu_state(cpu);
	bool media_first = is_fast(cpu);

	/*
	 * With more media threads than fast cores the slow cores help, in turn
	 * with other work, so that neither side waits for ever.
	 */
	if (!media_first && state && pick_fast_core(NULL, NULL) < 0) {
		state->media_turn = !state->media_turn;
		media_first = state->media_turn;
	}
	if (!scx_bpf_dsq_move_to_local(media_first ? DSQ_MEDIA : DSQ_OTHER, 0))
		scx_bpf_dsq_move_to_local(media_first ? DSQ_OTHER : DSQ_MEDIA, 0);
}

void BPF_STRUCT_OPS(m5_running, struct task_struct *p)
{
	struct m5_cpu __arena *state = cpu_state(scx_bpf_task_cpu(p));

	if (time_before(vtime_now, p->scx.dsq_vtime))
		vtime_now = p->scx.dsq_vtime;
	if (state) {
		state->media_now = is_media(p);
		state->since = bpf_ktime_get_ns();
	}
}

void BPF_STRUCT_OPS(m5_stopping, struct task_struct *p, bool runnable)
{
	struct m5_cpu __arena *state = cpu_state(scx_bpf_task_cpu(p));
	__u64 used;

	if (!state)
		return;
	/* The slice is no measure: the kernel refills it while nothing else waits. */
	used = bpf_ktime_get_ns() - state->since;
	scx_bpf_task_set_dsq_vtime(p, p->scx.dsq_vtime + scale_by_task_weight_inverse(p, used));
	if (is_media(p)) {
		state->media_ns += used;
		state->media_runs++;
	} else {
		state->other_ns += used;
		state->other_runs++;
	}
	state->media_now = 0;
}

void BPF_STRUCT_OPS(m5_enable, struct task_struct *p)
{
	scx_bpf_task_set_dsq_vtime(p, vtime_now);
}

s32 BPF_STRUCT_OPS_SLEEPABLE(m5_init)
{
	int err;

	shared = bpf_arena_alloc_pages(&arena, NULL, 1, NUMA_NO_NODE, 0);
	if (!shared)
		return -ENOMEM;
	err = scx_bpf_create_dsq(DSQ_MEDIA, -1);
	return err ?: scx_bpf_create_dsq(DSQ_OTHER, -1);
}

void BPF_STRUCT_OPS(m5_exit, struct scx_exit_info *ei)
{
	UEI_RECORD(uei, ei);
}

SCX_OPS_DEFINE(m5_ops,
	       .select_cpu	= (void *)m5_select_cpu,
	       .enqueue		= (void *)m5_enqueue,
	       .dispatch	= (void *)m5_dispatch,
	       .running		= (void *)m5_running,
	       .stopping	= (void *)m5_stopping,
	       .enable		= (void *)m5_enable,
	       .init		= (void *)m5_init,
	       .exit		= (void *)m5_exit,
	       .timeout_ms	= 10000U,
	       .name		= "m5_" M5_VERSION);
