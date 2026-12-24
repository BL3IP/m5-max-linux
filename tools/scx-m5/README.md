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
sudo systemctl restart scx-m5    # as a service, after installing a new version
```

The kernel needs `CONFIG_SCHED_CLASS_EXT=y`. If the program dies or a thread waits longer than ten seconds, the kernel returns to its standard scheduler by itself: after `kill -9` that took less than 0.2 s.

A running `sched_ext` scheduler can't be replaced in one step, the kernel refuses that. `systemctl reload` loads the rules of the running program once more, checks them and changes over in 0.3–0.4 s, during which the standard scheduler runs the threads. In two tests of 20 reloads no measuring thread waited longer than 0.8 ms. It does not read a new version from the disk yet (corrected on 2026-12-24, this text had said it does): use `restart` for that.

Temperature: the runs are spread over the P cores by their temperature, so the hottest one stays at 55–58 °C instead of 70–72 °C while one GPU thread works (3 rounds each, 7.3.0-95). A core that was heated to 80 °C beforehand still gets 86–106 of the next 700 runs; the standard scheduler left it out in the same test. An earlier version of this text said that it gets fewer runs than usual, which a repeat did not confirm.

The numbers of the P cores (12–17) and the number of cores are constants at the top of `scx_m5.bpf.c`.

Temperatures and counters sit in a page of memory that the scheduler and the program share (a BPF arena), so neither has to ask the other for them.
