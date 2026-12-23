// SPDX-License-Identifier: GPL-2.0
/* New connections go to the worker whose CPU has the shortest run queue. Workers sit on CPUs first_cpu .. first_cpu + n - 1. */
#include "vmlinux.h"
#include <bpf/bpf_helpers.h>

#define MAX_WORKERS 18
const volatile __u32 first_cpu = 12, n = 6;

struct {
	__uint(type, BPF_MAP_TYPE_REUSEPORT_SOCKARRAY);
	__uint(max_entries, MAX_WORKERS);
	__type(key, __u32);
	__type(value, __u64);
} workers SEC(".maps");

struct {
	__uint(type, BPF_MAP_TYPE_SOCKMAP);
	__uint(max_entries, 1);
	__type(key, __u32);
	__type(value, __u64);
} lookup_target SEC(".maps");

extern const struct rq runqueues __ksym;

SEC("sk_reuseport")
int steer(struct sk_reuseport_md *ctx)
{
	__u32 best = bpf_get_prandom_u32() % n, best_load = ~0U, start = best;

	for (__u32 i = 0; i < n && i < MAX_WORKERS; i++) {
		__u32 w = (start + i) % n;	/* a random start spreads ties */
		const struct rq *rq = bpf_per_cpu_ptr(&runqueues, first_cpu + w);

		if (rq && rq->nr_running < best_load) {
			best_load = rq->nr_running;
			best = w;
		}
	}
	bpf_sk_select_reuseport(ctx, &workers, &best, 0);
	return SK_PASS;
}

/* Every TCP port from 20000 to 20999 ends at one listening socket. */
SEC("sk_lookup")
int ports(struct bpf_sk_lookup *ctx)
{
	__u32 key = 0;
	struct bpf_sock *sk;
	long err;

	if (ctx->protocol != IPPROTO_TCP || ctx->local_port < 20000 || ctx->local_port > 20999)
		return SK_PASS;
	sk = bpf_map_lookup_elem(&lookup_target, &key);
	if (!sk)
		return SK_PASS;
	err = bpf_sk_assign(ctx, sk, 0);
	bpf_sk_release(sk);
	return err ? SK_DROP : SK_PASS;
}

char LICENSE[] SEC("license") = "GPL";
