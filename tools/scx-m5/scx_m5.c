/* SPDX-License-Identifier: GPL-2.0 */
/* Loads scx_m5, feeds it the core temperatures and prints what it did. SIGHUP loads it again. */
#include <dirent.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <bpf/bpf.h>
#include <scx/common.h>
#include "scx_m5.h"
#include "scx_m5.bpf.skel.h"

static volatile sig_atomic_t stop, again;
static char temp_file[M5_MAX_CPUS][300];

static void on_signal(int sig)
{
	if (sig == SIGHUP)
		again = 1;
	else
		stop = 1;
}

static double now_ms(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

/* Finds the hwmon inputs whose label is "Core <n>". */
static int find_temps(void)
{
	const char *root = "/sys/class/hwmon";
	DIR *all = opendir(root), *one;
	struct dirent *h, *e;
	char path[300], label[64];
	int found = 0, cpu;
	FILE *f;

	while (all && (h = readdir(all))) {
		snprintf(path, sizeof(path), "%s/%.60s", root, h->d_name);
		one = h->d_name[0] == '.' ? NULL : opendir(path);
		while (one && (e = readdir(one))) {
			size_t n = strlen(e->d_name);

			if (n < 7 || strcmp(e->d_name + n - 6, "_label"))
				continue;
			snprintf(path, sizeof(path), "%s/%.60s/%.60s", root, h->d_name, e->d_name);
			f = fopen(path, "r");
			if (!f)
				continue;
			if (fgets(label, sizeof(label), f) && sscanf(label, "Core %d", &cpu) == 1 && cpu >= 0 && cpu < M5_MAX_CPUS) {
				snprintf(temp_file[cpu], sizeof(temp_file[cpu]), "%s/%.60s/%.*s_input", root, h->d_name, (int)n - 6, e->d_name);
				found++;
			}
			fclose(f);
		}
		if (one)
			closedir(one);
	}
	if (all)
		closedir(all);
	return found;
}

static void feed_temps(struct m5_shared *s)
{
	for (int cpu = 0; cpu < M5_MAX_CPUS; cpu++) {
		FILE *f = temp_file[cpu][0] ? fopen(temp_file[cpu], "r") : NULL;
		int t;

		if (!f)
			continue;
		if (fscanf(f, "%d", &t) == 1 && t > 0)
			s->cpu[cpu].temp = t;
		fclose(f);
	}
	s->updates++;
}

static void report(const struct scx_m5 *skel)
{
	const struct m5_shared *s = skel->bss->shared;
	unsigned int first = skel->rodata->fast_first, last = first + skel->rodata->fast_nr;
	unsigned long long media[2] = {}, other[2] = {}, taken = 0;

	for (unsigned int c = 0; c < M5_MAX_CPUS; c++) {
		int fast = c >= first && c < last;

		media[fast] += s->cpu[c].media_ns;
		other[fast] += s->cpu[c].other_ns;
		taken += s->cpu[c].taken;
	}
	printf("media threads: %.2f s on fast cores, %.2f s on others; other work: %.2f and %.2f s; %llu times a core taken, %llu temperature updates\n",
	       media[1] / 1e9, media[0] / 1e9, other[1] / 1e9, other[0] / 1e9, taken, s->updates);
	printf("media runs per fast core (temperature):");
	for (unsigned int c = first; c < last; c++)
		printf(" %llu (%.0f)", s->cpu[c].media_runs, s->cpu[c].temp / 1000.0);
	printf("\n");
	fflush(stdout);
}

static struct scx_m5 *load(void)
{
	struct scx_m5 *skel = SCX_OPS_OPEN(m5_ops, scx_m5);

	SCX_OPS_LOAD(skel, m5_ops, scx_m5, uei);
	return skel;
}

int main(void)
{
	struct scx_m5 *skel;
	struct bpf_link *ops;
	int ticks = 0, failed;

	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);
	signal(SIGHUP, on_signal);
	printf("%d core temperatures found\n", find_temps());

	skel = load();
	ops = SCX_OPS_ATTACH(skel, m5_ops, scx_m5);
	printf("running\n");
	fflush(stdout);

	while (!stop && !UEI_EXITED(skel, uei)) {
		if (again) {
			/* The kernel runs one scheduler at a time: check the new one first, then change. */
			struct scx_m5 *next = load();
			double t = now_ms();

			again = 0;
			scx_m5__detach(skel);
			bpf_link__destroy(ops);
			ops = SCX_OPS_ATTACH(next, m5_ops, scx_m5);
			t = now_ms() - t;
			scx_m5__destroy(skel);
			skel = next;
			printf("reloaded in %.0f ms; until then the standard scheduler ran the threads\n", t);
		}
		feed_temps(skel->bss->shared);
		if (++ticks % 10 == 0)
			report(skel);
		usleep(500000);
	}
	report(skel);
	failed = !stop;
	bpf_link__destroy(ops);
	UEI_REPORT(skel, uei);
	scx_m5__destroy(skel);
	return failed;
}
