// SPDX-License-Identifier: GPL-2.0
/* Every TCP connection of one cgroup gets TCP_NODELAY. Whether SO_BUSY_POLL is allowed from here is counted. */
#include "vmlinux.h"
#include <bpf/bpf_helpers.h>

#define SOL_SOCKET 1
#define SOL_TCP 6
#define TCP_NODELAY 1
#define SO_BUSY_POLL 46

struct {
	__uint(type, BPF_MAP_TYPE_ARRAY);
	__uint(max_entries, 3);
	__type(key, __u32);
	__type(value, __s64);
} result SEC(".maps");	/* 0: connections, 1: last answer for TCP_NODELAY, 2: last answer for SO_BUSY_POLL */

SEC("sockops")
int tune(struct bpf_sock_ops *ctx)
{
	__u32 k[] = { 0, 1, 2 };
	int one = 1, usec = 50;
	__s64 *count, v;

	if (ctx->op != BPF_SOCK_OPS_ACTIVE_ESTABLISHED_CB && ctx->op != BPF_SOCK_OPS_PASSIVE_ESTABLISHED_CB)
		return 1;
	v = bpf_setsockopt(ctx, SOL_TCP, TCP_NODELAY, &one, sizeof(one));
	bpf_map_update_elem(&result, &k[1], &v, BPF_ANY);
	v = bpf_setsockopt(ctx, SOL_SOCKET, SO_BUSY_POLL, &usec, sizeof(usec));
	bpf_map_update_elem(&result, &k[2], &v, BPF_ANY);
	count = bpf_map_lookup_elem(&result, &k[0]);
	if (count)
		__sync_fetch_and_add(count, 1);
	return 1;
}

char LICENSE[] SEC("license") = "GPL";
