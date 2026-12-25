/* SPDX-License-Identifier: GPL-2.0 */
/* Memory that the scheduler and its program both see, without a map lookup. */
#ifndef SCX_M5_H
#define SCX_M5_H

#define M5_MAX_CPUS 32
/* The kernel shows it in /sys/kernel/sched_ext/root/ops. Raise it with every change of the rules. */
#define M5_VERSION "2"

struct m5_cpu {
	unsigned int temp;		/* written by the program, in 1/1000 C */
	unsigned int media_now;		/* 1 while a media thread runs here */
	unsigned int media_turn;	/* which queue a slow core asks first */
	unsigned long long taken;	/* how often a media thread took this core from other work */
	unsigned long long since;	/* when the running thread started */
	unsigned long long media_ns;
	unsigned long long other_ns;
	unsigned long long media_runs;
	unsigned long long other_runs;
};

struct m5_shared {
	unsigned long long updates;	/* counts the program's temperature updates */
	struct m5_cpu cpu[M5_MAX_CPUS];
};

#endif
