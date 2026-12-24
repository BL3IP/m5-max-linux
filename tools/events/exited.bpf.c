// SPDX-License-Identifier: GPL-2.0
/* Writes the names of every program that ends, and of its ancestors, into a ring buffer. m5-events
 * reads them when a program such as cp was faster than its look into /proc. */
#include "vmlinux.h"
#include <bpf/bpf_core_read.h>
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_tracing.h>

#define NAMES 8
#define SIZE (1 << 20)		/* room for 7,281 programs */

struct ended {
	u32 pid;
	char name[NAMES][16];
};

struct {
	__uint(type, BPF_MAP_TYPE_RINGBUF);
	__uint(max_entries, SIZE);
} exited SEC(".maps");

u64 lost;

SEC("tp_btf/sched_process_exit")
int BPF_PROG(on_exit, struct task_struct *task)
{
	u32 pid = BPF_CORE_READ(task, tgid);
	struct ended *e;

	if (pid != BPF_CORE_READ(task, pid))	/* a thread, not the program */
		return 0;
	e = bpf_ringbuf_reserve(&exited, sizeof(*e), 0);
	if (!e) {
		__sync_fetch_and_add(&lost, 1);
		return 0;
	}
	e->pid = pid;
	for (int i = 0; i < NAMES; i++) {
		if (task && BPF_CORE_READ(task, tgid)) {
			BPF_CORE_READ_STR_INTO(&e->name[i], task, comm);
			task = BPF_CORE_READ(task, real_parent);
		} else {
			__builtin_memset(e->name[i], 0, sizeof(e->name[i]));
			task = NULL;
		}
	}
	/* Wake the reader only when the buffer is half full. */
	bpf_ringbuf_submit(e, bpf_ringbuf_query(&exited, BPF_RB_AVAIL_DATA) < SIZE / 2 ? BPF_RB_NO_WAKEUP : BPF_RB_FORCE_WAKEUP);
	return 0;
}

char _license[] SEC("license") = "GPL";
