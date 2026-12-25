/* SPDX-License-Identifier: GPL-2.0 */
/*
 * Loads scx_m5, feeds it the core temperatures and prints what it did.
 *
 *   scx_m5                run the scheduler; SIGHUP starts the file on the disk in its place
 *   scx_m5 --check        only ask the kernel whether it accepts these rules
 *   scx_m5 --reload PID   check, then let the running program PID change over to this file and
 *                         wait until the kernel runs this version; fails if any of that fails
 */
#include <dirent.h>
#include <errno.h>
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

/*
 * Holds the signals back while one program hands over to the next. They stay pending across
 * execv(), so a stop that comes in between isn't lost; the new program lets them through.
 */
static void hold_signals(int how)
{
	sigset_t set;

	sigemptyset(&set);
	sigaddset(&set, SIGINT);
	sigaddset(&set, SIGTERM);
	sigaddset(&set, SIGHUP);
	sigprocmask(how, &set, NULL);
}

static void kernel_says(const char *name, char *text, size_t size)
{
	char path[100];
	FILE *f;

	snprintf(path, sizeof(path), "/sys/kernel/sched_ext/%s", name);
	f = fopen(path, "r");
	if (!f || !fgets(text, size, f))
		text[0] = 0;
	if (f)
		fclose(f);
	text[strcspn(text, "\n")] = 0;
}

static struct scx_m5 *load(void)
{
	struct scx_m5 *skel = SCX_OPS_OPEN(m5_ops, scx_m5);

	SCX_OPS_LOAD(skel, m5_ops, scx_m5, uei);
	return skel;
}

/* Runs from the new file, before the old one is disturbed: load() ends the program if the kernel refuses the rules. */
static int reload(int pid)
{
	char before[40], seq[40], state[40], ops[140];

	scx_m5__destroy(load());
	kernel_says("enable_seq", before, sizeof(before));
	if (pid <= 1 || kill(pid, SIGHUP)) {
		fprintf(stderr, "no running scx_m5 to change over\n");
		return 1;
	}
	for (int i = 0; i < 200; i++) {
		usleep(50000);
		if (kill(pid, 0))
			break;
		kernel_says("enable_seq", seq, sizeof(seq));
		kernel_says("state", state, sizeof(state));
		kernel_says("root/ops", ops, sizeof(ops));
		if (strcmp(before, seq) && !strcmp(state, "enabled") && !strcmp(ops, "m5_" M5_VERSION)) {
			printf("version " M5_VERSION " runs\n");
			return 0;
		}
	}
	kernel_says("state", state, sizeof(state));
	fprintf(stderr, "version " M5_VERSION " did not start, sched_ext is %s\n", state);
	return 1;
}

int main(int argc, char **argv)
{
	struct scx_m5 *skel;
	struct bpf_link *ops;
	int ticks = 0, failed;
	char *since = getenv("SCX_M5_SINCE");

	if (argc == 2 && !strcmp(argv[1], "--check")) {
		scx_m5__destroy(load());
		printf("the kernel accepts version " M5_VERSION "\n");
		return 0;
	}
	if (argc == 3 && !strcmp(argv[1], "--reload"))
		return reload(atoi(argv[2]));
	if (argc != 1) {
		fprintf(stderr, "usage: scx_m5 [--check | --reload PID]\n");
		return 2;
	}

	signal(SIGINT, on_signal);
	signal(SIGTERM, on_signal);
	signal(SIGHUP, on_signal);
	hold_signals(SIG_UNBLOCK);
	printf("%d core temperatures found\n", find_temps());

	skel = load();
	ops = SCX_OPS_ATTACH(skel, m5_ops, scx_m5);
	printf("version " M5_VERSION " running\n");
	if (since)
		printf("reloaded in %.0f ms; until then the standard scheduler ran the threads\n", now_ms() - atof(since));
	fflush(stdout);

	while (!stop && !UEI_EXITED(skel, uei)) {
		if (again) {
			char t[40];

			/* The kernel runs one scheduler at a time, so this one has to stop first. */
			again = 0;
			hold_signals(SIG_BLOCK);
			snprintf(t, sizeof(t), "%.3f", now_ms());
			setenv("SCX_M5_SINCE", t, 1);
			scx_m5__detach(skel);
			bpf_link__destroy(ops);
			fflush(NULL);
			execv(argv[0], (char *[]){ argv[0], NULL });

			/* Only reached if the file can't be started: go on with the rules in memory. */
			fprintf(stderr, "%s: %s, the old version goes on\n", argv[0], strerror(errno));
			hold_signals(SIG_UNBLOCK);
			scx_m5__destroy(skel);
			skel = load();
			ops = SCX_OPS_ATTACH(skel, m5_ops, scx_m5);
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
