// SPDX-License-Identifier: GPL-2.0
/* Remembers the names of the last processes that ended, and of their ancestors. m5-events asks
 * for them when a program such as cp was faster than its look into /proc. */
#include "vmlinux.h"
#include <bpf/bpf_core_read.h>
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_tracing.h>

#define NAMES 8

struct lineage {
	char name[NAMES][16];
};

struct {
	__uint(type, BPF_MAP_TYPE_LRU_HASH);
	__uint(max_entries, 4096);
	__type(key, u32);
	__type(value, struct lineage);
} exited SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_PERCPU_ARRAY);
	__uint(max_entries, 1);
	__type(key, u32);
	__type(value, struct lineage);
} scratch SEC(".maps");

SEC("tp_btf/sched_process_exit")
int BPF_PROG(on_exit, struct task_struct *task)
{
	u32 zero = 0, pid = BPF_CORE_READ(task, tgid);
	struct lineage *all = bpf_map_lookup_elem(&scratch, &zero);

	if (!all || pid != BPF_CORE_READ(task, pid))	/* a thread, not the program */
		return 0;
	for (int i = 0; i < NAMES; i++) {
		if (task && BPF_CORE_READ(task, tgid)) {
			BPF_CORE_READ_STR_INTO(&all->name[i], task, comm);
			task = BPF_CORE_READ(task, real_parent);
		} else {
			__builtin_memset(all->name[i], 0, sizeof(all->name[i]));
			task = NULL;
		}
	}
	bpf_map_update_elem(&exited, &pid, all, BPF_ANY);
	return 0;
}

char _license[] SEC("license") = "GPL";
