# scx_m5: graphics and video first, on the fast cores

A small CPU scheduler for the M5 Max, written for the kernel's `sched_ext`. It answers one question that the standard scheduler can't: which threads feed the GPU and the video engines?

- A thread that called the GPU driver or a video driver in the last 100 ms counts as a *media thread*. The scheduler notices that by itself, no list of names is needed.
- Media threads run on the six P cores, in turn on those that are idle and not much warmer than the coolest. If none is idle, they take one from other work at once.
- Kernel threads run as soon as they wake up, because drivers finish their jobs there.
- Everything else shares all cores by weighted run time.

## What it does

MacBook Pro 14" with M5 Max (J714c), kernel 7.3.0 with the options of [fedora-aurora#1027](https://github.com/aurora-silicon/fedora-aurora/pull/1027), beside 36 busy loops on 18 CPUs. Two rounds each, taken in turn:

| | Standard scheduler | scx_m5 |
|---|---:|---:|
| Wake-up delay of 2 GPU or video threads, 99% | 3.0–6.9 ms | **0.055 ms** |
| The same with 24 threads | 7.0–8.0 ms | **1.1 ms** |
| Frames per second of a 200 fps loop | 143–166 | **198** |
| `glmark2` build, off-screen, fps | 13,161–15,896 | **40,197–44,147** |
| Encoding 600 frames of 1080p H.264 | 2.25–2.26 s | 2.22–2.25 s |

`latency.py` is the test behind the first three rows. Raw output: [data](../../data/bench/j714c-scx-m5-20261223.txt).

This is about a machine under full load. On an idle one there is nothing to gain. The busy loops get less time on the P cores while media threads need them.

## Use

```
./build.sh /path/to/linux        # a kernel tree (tested with 7.4)
sudo ./scx_m5                    # Ctrl-C gives the CPUs back to the standard scheduler
sudo systemctl reload scx-m5     # as a service, after installing a new version
```

The kernel needs `CONFIG_SCHED_CLASS_EXT=y`. If the program dies or a thread waits longer than ten seconds, the kernel returns to its standard scheduler by itself: after `kill -9` that took less than 0.2 s.

A running `sched_ext` scheduler can't be replaced in one step, the kernel refuses that. After installing a new version, `sudo systemctl reload scx-m5` does it in two:

1. The new program asks the kernel to check its rules. If the kernel refuses them, or the file is damaged, the reload fails and the old version keeps running without a break.
2. The new program takes over from the old one. The standard scheduler runs the threads for 0.3–0.6 s in between.

`cat /sys/kernel/sched_ext/root/ops` shows which version is running. If new rules pass the check but fail on starting, the reload fails too, the standard scheduler takes over, and the service tries again every ten seconds. The first version shows up there as `m5` and doesn't know this way yet: change from it with `restart`.

In a test of 20 reloads, two versions in turn, the one just installed was running each time, and none of six measuring threads waited longer than 0.4 ms (7.3.0-95). Raw output, also of the refused and the damaged version: [data](../../data/bench/j714c-scx-m5-reload-20261224.txt).

Temperature: the runs are spread over the P cores by their temperature, so the hottest one stays at 55–58 °C on average instead of 67–72 °C while one GPU thread works (two starts of 7.3.0-95 with 3 rounds each). A core that was heated to 77–80 °C beforehand is left out for the first second: it got at most 1 of 71 runs (3 rounds in the second start). After at most two seconds it takes part again, with 86–106 of the first 700 runs (an even share would be 117); once its last reading was still 74 °C at that moment, and why isn't known. The standard scheduler hardly used it (0–2 of 700), but put 32–90% of all runs on a single core. The one early run on the hot core was probably the very first: a thread only counts as a media thread once it has called the driver, and gets another core the next time it wakes up. Raw output: [data](../../data/bench/j714c-scx-m5-heat-20261224.txt).

The numbers of the P cores (12–17) and the number of cores are constants at the top of `scx_m5.bpf.c`.

Temperatures and counters sit in a page of memory that the scheduler and the program share (a BPF arena), so neither has to ask the other for them.
