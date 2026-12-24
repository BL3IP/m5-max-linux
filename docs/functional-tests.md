# Functional tests: storage, media engines, GPU

J714c (M5 Max, 18 CPUs, 128 GB), Aurora Fedora Remix 45, package kernel
`7.3.0-78.fc45.aurora`, Mesa `27.0.0-devel` (Borealis), all tests on
2026-12-21. Scripts are in [`tools/bench/`](../tools/bench), raw results in
[`data/bench/`](../data/bench). Each run checks the kernel log afterwards for
new fault, timeout, reset or IOMMU lines: there were none in any run below,
except the looped JPEG decode on the package kernel described under
[JPEG and ProRes engines](#jpeg-and-prores-engines) (fixed upstream in
#7243, not yet in a package kernel).

Re-checked the same day after updating to the release-80 packages (kernel
`7.3.0-80.fc45.aurora`, Mesa `27.0.0-13`). Six AVD streams still decode
bit-exact against ffmpeg's software decoders: H.264 1080p and 2160p, HEVC 8-
and 10-bit 2160p, VP9 profile 2, and AV1 10-bit. All 14 Neural Engine chain
runs still match the simulator at 0 ULP. A 1-in-1000 sample of the Vulkan CTS
gives the same result as before: 2,059 pass, 1,155 skip, and the 2 known FP8
crashes. The four Vulkan bugs below still reproduce with that Mesa.

## NVMe (APPLE SSD AP2048Z, `apple-nvme`)

`fio` 30 s per test after a 5 s ramp, `io_uring`, `--direct=1`, incompressible
data. Reads go to the raw namespace read-only. Writes go to a 32 GiB file in a
NOCOW directory, so btrfs `zstd:1` compression does not inflate the numbers.

| Test | Bandwidth | IOPS | Mean latency | p99 |
|---|---:|---:|---:|---:|
| Sequential read 1 MiB QD32 | 9033 MiB/s | 9.0 k | 3.5 ms | 3.8 ms |
| Sequential write 1 MiB QD32 | 5238 MiB/s | 5.2 k | 5.9 ms | 6.0 ms |
| Random read 4 KiB QD1 | 115 MiB/s | 29.5 k | 28 µs | 90 µs |
| Random read 4 KiB QD32 × 4 | 1143 MiB/s | 293 k | 433 µs | 1.3 ms |
| Random write 4 KiB QD1 | 80 MiB/s | 20.4 k | 34 µs | 44 µs |
| Random write 4 KiB QD32 × 4 | 772 MiB/s | 198 k | 627 µs | 733 µs |
| Mixed 70/30 4 KiB QD16 × 4 | 770 + 330 MiB/s | 197 k + 84 k | 257 / 118 µs | 1.7 / 0.3 ms |
| 4 KiB write + `fsync` each | — | 166 | fsync 6.0 ms | 6.8 ms |
| 4 KiB write, `O_DSYNC` | — | 166 | 6.0 ms | 7.0 ms |

- A flush costs about 6 ms, so synchronous single-writer workloads top out
  near 166 commits/s. That is the cost of the controller's volatile write
  cache (`vwc` = 1) being flushed on every barrier.
- Controller temperature went from 35 °C to 44 °C over the whole run (SMART
  log). `fstrim /` trimmed 1.2 TiB in 1.2 s; the root mounts with
  `discard=async`.
- The controller reports a single power state, no APST (`apsta` = 0) and no
  warning or critical temperature thresholds, so `nvme_core`'s APST latency
  setting has nothing to act on. Power management sits in the Apple
  coprocessor rather than in NVMe power states.

## Video decode (AVD) and encode (AVE) through VA-API

`libva-v4l2-request-avd` 1.3.r11 with `avd-fw` 0.1-7; `vainfo` lists
H.264 CB/Main/High, HEVC Main/Main10, VP9 Profile 0/2 and AV1 Profile 0
decode, and H.264/HEVC encode with CBR, VBR, CQP and ICQ rate control. The
user needs to be in the `video` and `render` groups; without them `vainfo`
fails with a misleading "no V4L2 Request API decoder" message.

Sources are 5 s synthetic clips (`testsrc2` with temporal noise): 1080p60,
2160p30 8-bit and 2160p30 10-bit. Each stream is decoded on AVD and in
software, and the per-frame MD5 of the output planes is compared.

| Decode on AVD | Bit-exact vs software | AVD fps | Software fps (18 threads) |
|---|---|---:|---:|
| H.264 High 2160p30 | 150/150 | 126 | 135 |
| H.264 High 1080p60, 2 B-frames | 300/300 | 517 | 497 |
| HEVC Main 1080p60 | 300/300 | 656 | 129 |
| HEVC Main 2160p30 | 150/150 | 187 | 61 |
| HEVC Main10 2160p30 | 150/150 | 112 | — |
| VP9 Profile 0 2160p30 | 150/150 | 104 | 123 |
| VP9 Profile 2 2160p30 (10-bit) | 150/150 | 47 | — |
| AV1 Main 2160p30 | 150/150 | 201 | 132 |
| AV1 Main 2160p30 10-bit | 150/150 | 124 | — |

| Encode on AVE | fps | Bitrate (target) | PSNR-Y vs source |
|---|---:|---:|---:|
| H.264 High 1080p60 | 189 | 20.1 Mb/s (20) | 30.74 dB |
| H.264 High 2160p30 | 56 | 40.4 Mb/s (40) | 30.97 dB |
| HEVC Main 1080p60 | 179 | 15.1 Mb/s (15) | 30.92 dB |
| HEVC Main 2160p30 | 60 | 40.5 Mb/s (40) | 31.12 dB |
| HEVC Main10 2160p30 | 60 | 40.5 Mb/s (40) | 31.17 dB |
| HEVC CBR 10 Mb/s | 185 | 10.0 Mb/s, max 1 s window 10.2 | 30.87 dB |
| HEVC VBR 10 Mb/s | 173 | 10.0 Mb/s | 30.87 dB |
| HEVC CQP 28 | 140 | 16.3 Mb/s | 30.96 dB |

For reference, software encodes of the same 2160p30 source: VP9 (`libvpx`
realtime, cpu-used 8) 62 fps, AV1 (`SVT-AV1` preset 10) 105 fps.

- **Every decoded frame matched software bit for bit**, for all four codecs
  and both bit depths.
- AVE holds the requested bitrate within 1.5 % at 1080p and 2160p.
- **Concurrency:** AVD decodes scale to about 220 fps of 2160p30 HEVC in
  total across 2–8 parallel streams. AVE accepts **two** encode sessions at
  once; a third gets `EBUSY` ("failed to start V4L2 encoder session: Device or
  resource busy") instead of queueing. Two parallel 2160p30 HEVC encodes run
  at 67 fps combined.
- The ffmpeg `*_v4l2m2m` encoders and the `libopenh264` stub fail with
  `EINVAL` on this input; VA-API (`h264_vaapi`, `hevc_vaapi`) is the working
  path, and GStreamer exposes the same engines as `vah264enc`/`vah265enc`
  and `vah264dec`/`vah265dec`/`vavp9dec`/`vaav1dec`.

### JPEG and ProRes engines

Driven through `v4l2-ctl` on a 1080p `testsrc2` frame
([`jpeg-prores.sh`](../tools/bench/jpeg-prores.sh), results in
[`j714c-jpeg-prores-20261221.tsv`](../data/bench/j714c-jpeg-prores-20261221.tsv)).
Both encoders only queue a raw frame that fills the driver's `sizeimage`. The
chroma plane follows the 1080 luma rows directly, and the padding goes at the
end (3,118,080 B for JPEG NV12, 4,177,920 B for ProRes NV16). A frame that is
too short is never queued, and the encoder returns an empty buffer.

| Engine | Test | Result |
|---|---|---|
| JPEG encode (`apple-jpeg`) | quality 75 / 95 | 77.6 / 143.0 KB, PSNR-Y 43.4 / 55.2 dB against the source |
| JPEG encode | 240 frames, q90 | 887 fps; every frame decodes in ffmpeg |
| JPEG decode (`apple-jpeg-dec`) | one frame, against ffmpeg's decoder | 77.5 dB PSNR-Y (IDCT rounding) |
| JPEG decode, with the #7243 fix | 240 frames, to a file | 804–816 fps; looped frames byte-identical to a single decode |
| ProRes encode (`apple-prores`) | Proxy / LT / 422 / HQ from NV16 | 96 / 219 / 281 / 378 KB; 40.8 / 60.8 / 65.9 / 74.2 dB average PSNR |
| ProRes encode | 4444 / 4444 XQ from NV24 | 575 / 598 KB, 4:4:4 10-bit; 73.2 / 74.0 dB |
| ProRes decode (`apple-prores-decode`) | the HQ frame | identical to the source frame (every sample); Proxy decodes to the same 40.8 dB as ffmpeg's decoder |
| ProRes encode / decode | 240 frames, HQ | 2,725 / 2,078 fps (written to a file; every output byte accounted for) |

The 16-bit decode format (`P216`) matches ffmpeg's 10-bit decode to within
one step for 99.99 % of samples (Proxy frame; largest difference 4). 4444 profiles need 4:4:4 input: from NV16
they produce the same stream as 422.

**Fault found:** stopping a JPEG decode while more JPEGs are still queued
(`v4l2-ctl --stream-loop`) left the engine's DART timing out on TLB
invalidation in 7 of 9 attempts. After that the engine could not allocate
buffers until a reboot. In one boot, using the second JPEG engine afterwards
reset the Mac. Single-frame decodes (48 runs) and looped encodes were clean.
Reported as
[aurora-silicon/linux#7238](https://github.com/aurora-silicon/linux/issues/7238).

**Cause and fix:** STREAMOFF reset the engine while a job of the same stream
was still running, so vb2 unmapped buffers the engine still had DMA
outstanding on, and the DART could not invalidate them. ftrace shows a job
starting, STREAMOFF 0.4 ms later, and the reset at once. Suspend and unbind
already waited for the running job; STREAMOFF now does the same
([aurora-silicon/linux#7243](https://github.com/aurora-silicon/linux/pull/7243),
with a KUnit case that fails without it). On a dev kernel with the fix, over
two boots, [`jpeg-streamoff.sh`](../tools/bench/jpeg-streamoff.sh) stopped
300 looped decodes mid-queue (260 on the first engine, 40 on the second) with
no DART timeout. The decode rate in the table comes from that kernel. The
merged fix passed the same script on a kernel built from Aurora's `main` at
384076395996, with 60 rounds: 150 looped decodes on the first engine and 20
on the second, no DART timeout, and 803 fps for 240 looped frames
([log](../data/bench/j714c-jpeg-streamoff-main-20261221.txt)).
[`jpeg-prores.sh`](../tools/bench/jpeg-prores.sh) still only runs
single-frame decodes, because the package kernels (78 and 80) do not have the
fix yet.

## GPU (AGX G17C, Mesa Borealis)

Vulkan 1.4.370 with 231 extensions; OpenGL 4.6 compatibility profile;
OpenCL through rusticl. Features confirmed present: shaderFloat64/Int64/
Float16/Int8, subgroup size control (subgroup 32), ray query and acceleration
structures, mesh and task shaders, cooperative matrix, robustness2 and null
descriptors, sparse binding and sparse residency buffers, timeline
semaphores, buffer device address, descriptor indexing, dynamic rendering,
synchronization2, transform feedback, geometry and tessellation shaders,
multi-draw indirect, float32 buffer atomic add, 64-bit integer atomics in
buffers and shared memory (400 of 400 conformance tests; an earlier version of
this page said absent, because the script looked for a wrong name). Absent:
fragment shading rate. The full list is in
[`j714c-vulkan-features-20261221.tsv`](../data/bench/j714c-vulkan-features-20261221.tsv).

| Benchmark | Result |
|---|---:|
| vkmark, headless 1920×1080 | 31112 |
| glmark2 (GL 4.6, GBM offscreen 1920×1080) | 29641 |
| glmark2-es2 (GBM offscreen 1920×1080) | 30237 |
| clpeak Vulkan fp32 | 16.2 TFLOPS |
| clpeak Vulkan fp16 (half2) | 32.2 TFLOPS |
| clpeak Vulkan int32 | 8.2 TOPS |
| clpeak Vulkan global memory bandwidth | 542 GB/s |
| clpeak OpenCL (rusticl) fp32 / fp16 | 15.3 / 29.1 TFLOPS |
| clpeak OpenCL global memory bandwidth (float16) | 510 GB/s |
| clpeak Vulkan dispatch latency | 79 µs |

### llama.cpp on Vulkan

llama.cpp built from source with `GGML_VULKAN=ON`, model
Qwen2.5-1.5B-Instruct Q4_K_M (1.04 GiB), `llama-bench` 3 repetitions. The
Vulkan backend reports `uma: 1 | fp16: dot2 | bf16: 1 | matrix cores:
NV_coopmat2`.

| Backend | Prompt 512 tok/s | Generate 128 tok/s |
|---|---:|---:|
| Vulkan, all layers on the GPU | 10391 | 289 |
| Vulkan + flash attention, prompt 2048 | 9908 | 292 |
| CPU only, 18 threads | 672 | 30 |

A greedy 48-token completion produced byte-identical text on the GPU and on
the CPU.

### Vulkan CTS

The full `vulkan-cts-1.4.7.1` mustpass (`vk-default.txt`, 3,215,124 cases)
ran on the M5 Max with `mesa-aurora-vulkan-drivers-27.0.0-12` (Mesa
27.0.0-devel git-ff856dd1b1) and kernel `7.3.0-78.fc45.aurora`. It ran
through deqp-runner 0.24.0 in 16 interleaved slices, 3 h 0 min in all. The
run was guarded:

- at most two jobs, because `-j 4` hard-locks this GPU
  ([linux#3621](https://github.com/aurora-silicon/linux/issues/3621));
- `ray_query.stress` single-threaded
  ([mesa#543](https://github.com/aurora-silicon/mesa/issues/543));
- WSI skipped, since the run is headless;
- the 30 s hardware watchdog armed through systemd, so a hang would reset the
  machine.

It finished with no hang and no reset.

| Status | Cases |
|---|---:|
| Pass | 2,089,777 |
| Not supported (Skip) | 1,125,037 |
| Warning (QualityWarning) | 115 |
| Flake (failed, then passed on retry) | 81 |
| Crash | 97 |
| Fail | 13 |
| Timeout | 4 |

Every one of the 310 cases that did not pass or skip was re-run on its own in
a fresh process:

| What | Cases | Result alone | Issue |
|---|---:|---|---|
| E4M3 cooperative-matrix `reduce_sum_*` | 72 | fails | [mesa#2416](https://github.com/aurora-silicon/mesa/issues/2416), closed as a CTS tolerance bug |
| Cooperative-matrix 64-bit indexing with a tensor layout | 9 | fails at element 0x3FFFFFFC, the 4 GiB boundary; row-major passes | [mesa#3432](https://github.com/aurora-silicon/mesa/issues/3432), fixed by [mesa#3441](https://github.com/aurora-silicon/mesa/pull/3441) |
| graphicsfuzz `cov-nested-loops-while-min-iterator-condition-always-false` | 1 | the AGX3 binary packer refuses the fragment shader | [mesa#3433](https://github.com/aurora-silicon/mesa/issues/3433), fixed by [mesa#3451](https://github.com/aurora-silicon/mesa/pull/3451) |
| `shader_quad_control.divergent_condition` | 1 | fails | [mesa#3434](https://github.com/aurora-silicon/mesa/issues/3434), fixed by [mesa#3447](https://github.com/aurora-silicon/mesa/pull/3447) |
| `pipeline.no_queues.*.mesh` | 3 | SIGSEGV or hang in `hk_compile_shader_impl` | [mesa#3435](https://github.com/aurora-silicon/mesa/issues/3435), fixed by [mesa#3444](https://github.com/aurora-silicon/mesa/pull/3444) |
| `ray_tracing_pipeline.build.cpu.level_instances.*_1048576_1_1` | 2 | pass in 291 s and 308 s; the host-side build is single-threaded and only exceeded the 120 s timeout | |
| `api.driver_properties.conformance_version`, `driver_id_match` | 2 | expected: the driver reports conformance 0.0.0.0 and an ID the CTS does not list | |
| Multi-queue synchronization (timeline, binary, fence) | 92 | pass | |
| `glsl.texture_functions.textureProj*Offset` | 9 | pass; all 1,870 such cases also passed 3 times at `-j 2` | |
| `copy_and_blit.use_after_copy` r8g8b8 1024×1024, `dynamic_rendering` random | 4 | pass | |
| QualityWarnings (pipeline cache, global priority, allocation callbacks) | 115 | warnings, not failures | |

Two notes on the table:

- **The multi-queue synchronization failures** look like the cross-case
  interaction in
  [mesa#2423](https://github.com/aurora-silicon/mesa/issues/2423). That
  issue was closed as fixed by linux#5578, which kernel 78 already includes.
  The difference here is that these are rare (92 of 29,497 multi-queue cases) and
  never reproduce alone.
- **One GPU fault in the whole run:** the r8g8b8 `use_after_copy` case got
  `VK_ERROR_DEVICE_LOST`. The kernel logged a GPU page fault on a write,
  blamed that queue, and recovered the GPU by itself (`recovery gen=1 …
  resumed`). The case passed on retry and when run alone.

Per-slice counts and every non-passing case with its re-run result:
[`j714c-vulkan-cts-slices-20261221.tsv`](../data/bench/j714c-vulkan-cts-slices-20261221.tsv),
[`j714c-vulkan-cts-nonpass-20261221.tsv`](../data/bench/j714c-vulkan-cts-nonpass-20261221.tsv).
Scripts:

- [`cts-build.sh`](../tools/bench/cts-build.sh) builds deqp-vk and
  deqp-runner on the M5.
- [`cts-run.sh`](../tools/bench/cts-run.sh) is the guarded runner.
- [`cts-full.sh`](../tools/bench/cts-full.sh) runs the 16 slices and can be
  resumed.
- [`cts-summary.py`](../tools/bench/cts-summary.py) merges the slices.

## Kernel, CPU, memory, KVM, PCIe, Secure Enclave, sensors and radios

Three scripts test the function, not just the presence, of things the audit only finds. They print one TSV line per test and undo what they change. On release 80 all 41 pass/fail tests pass, with no kernel errors.

| Script | Data |
|---|---|
| [`tools/m5-functest.sh`](../tools/m5-functest.sh) | [kernel, CPU, memory, KVM, network](../data/functional/j714c-release80-kernel-cpu-memory-kvm-net-20261221.tsv) |
| [`tools/m5-functest-hw.sh`](../tools/m5-functest-hw.sh) | [NVMe, PCIe, Secure Enclave, power](../data/functional/j714c-release80-nvme-pcie-sep-power-20261222.tsv) |
| [`tools/m5-functest-io.sh`](../tools/m5-functest-io.sh) | [sensors, SMC, Wi-Fi, Bluetooth](../data/functional/j714c-release80-sensors-wifi-bluetooth-20261222.tsv) |

| Area | Result |
|---|---|
| CPU clock | idle to 90% of the maximum in 4 to 6 ms on every cluster; 4380 and 4608 MHz reached |
| Memory | 240 GB/s read and write with 18 threads; 64 of 64 huge pages of 32 MB |
| Wake-up latency, all cores loaded | 1 µs on average, 23 µs at worst (`SCHED_FIFO`, 20 s) |
| Memory pressure | an out-of-memory service is stopped inside its own cgroup |
| KVM | a 4-CPU guest boots in 0.31 s |
| NVMe | 5,900 to 9,600 IOPS at queue depth 1, about 390,000 at 256; a flush takes 6 ms; no power state transitions (not supported by the controller) |
| PCIe | both links at the highest speed both ends support; 0 AER errors; all 37 IOMMU groups translated |
| Secure Enclave | a key made inside it signs in 89 ms, and OpenSSH verifies the signature |
| Motion sensors | gravity reads 9.72 m/s²; accelerometer and gyroscope stream at 99 Hz with gaps under 11 ms |
| SMC | 351 sensor channels found and readable |
| Wi-Fi | 5 GHz, 160 MHz, EHT: 646 Mbit/s up and 902 Mbit/s down over TCP; no loss with power save on |
| Bluetooth | LE scan finds 82 devices next to Wi-Fi traffic without packet loss |

A tip for the motion sensors: `iio-sensor-proxy` detaches the trigger when it stops using a sensor. A buffer then refuses to start with `EINVAL` until you write the sensor's own trigger name to `trigger/current_trigger`.

## Second round: crypto, containers, BPF, storage, GPU, browser, conformance

[`tools/m5-functest-extra.sh`](../tools/m5-functest-extra.sh) covers what the three scripts above leave out. All results are in [one TSV](../data/functional/j714c-second-round-20261222.tsv); the findings:

| Area | Result |
|---|---|
| Disk encryption | `dm-crypt` with AES-XTS reads 28.9 GB/s, more than twice what the SSD delivers (12.0 GB/s) |
| x86-64 containers | run with `qemu-user-static-x86`. Without it they don't start: the packaged dispatcher has no emulator that works inside a container |
| BPF | LSM hooks, CPU steering, task iterators, per-cgroup GPU accounting, and services with only `CAP_BPF` and `CAP_PERFMON` all work. To block mounts, hook `move_mount` too: today's `mount` never reaches `sb_mount` |
| Spectre v2 | the package kernel reports `Vulnerable: Unprivileged eBPF enabled`. `sysctl kernel.unprivileged_bpf_disabled=2` closes it; as a default in [fedora-aurora#1082](https://github.com/aurora-silicon/fedora-aurora/issues/1082) |
| Idle governor | `teo` wakes a CPU in 20 to 25 µs on average, the default `menu` in 31 to 35 µs, at the same idle power |
| Browser | Chromium draws WebGL and WebGPU on the M5 Max |
| GPU | 655,360 threads (64 groups of 256 on each of the 40 cores) can wait for each other; 0 of 254 shaders in vkmark and glmark2 spill registers |
| Secure Enclave | a key still signs after a deep sleep and after a restart |
| Not in this CPU | branch recorder (BRBE), SPE, SSBS, asynchronous memory tagging |

### Memory latency and page size

A chain of random pointers on one P core ([`memlat.c`](../tools/bench/memlat.c)), in ns per load:

| Data | 16 KB pages | 2 MB | 32 MB |
|---|---:|---:|---:|
| 8 GB | 123.5 | 115.8 | 113.1 |
| 64 GB | 163.5 | 160.4 | 112.8 |

Huge pages of 32 MB pay off for large data sets. Measure with real pointers: if every location holds the same value, the M5 guesses it and runs ahead, and the same test shows 55 ns on an M core.

### What the conformance tests found

- **ProRes colours:** the decoder labelled every video Rec. 709. An HDR file came out 34 dB away from the software decoder, now 86 dB. Fix: [linux#7732](https://github.com/aurora-silicon/linux/pull/7732).
- **`v4l2-compliance`:** ProRes (both nodes) and AVE pass completely with that fix. AVD and the scaler each had one real fault more, fixed in [linux#7733](https://github.com/aurora-silicon/linux/pull/7733); what is left there is explained in that pull request.
- **ARM64 self-tests:** 28 of 70 programs reported errors on this CPU, all of them wrong assumptions in the tests (SME without SVE, no asynchronous tagging). With [linux#7737](https://github.com/aurora-silicon/linux/pull/7737) all are clean.
- **gdb:** 18.1 can't run any program on this Mac: `Unable to fetch SVE/SSVE vector length: Invalid argument.` The CPU has SME but no SVE, and gdb asks the kernel for the SVE registers anyway. It is reported with a patch as [gdb bug 34701](https://sourceware.org/bugzilla/show_bug.cgi?id=34701), there for the M4; gdb built with that patch works here. Until it is fixed, use lldb (23.1.8 works).

## Third round: display, memory, browser, networking, Bluetooth

Kernel 7.3.0-80, 2026-12-23. All rows are in [one TSV](../data/functional/j714c-third-round-20261223.tsv); the findings:

| Area | Result |
|---|---|
| Display under load | the built-in panel at 120 Hz misses 1 of 4,799 refreshes while CPU, memory, GPU, SSD and video encoder run at full load, and the encoder keeps its speed |
| GPU sharing | full-HD frame jobs take 0.9 to 1.6 ms (99%: 1.7 to 5.7 ms) beside another program's compute dispatches of 100 to 400 ms. The slowest single one took 16.7 ms, two frames at 120 Hz |
| Pauses | memory is back at full speed 1.8 to 2.0 µs after a pause; the GPU turns itself off after 2 to 4 ms without work and then needs 0.6 to 0.9 ms for a small job instead of 0.1 |
| High memory | the SSD and the video decoder work with buffers up to 128 GB |
| Firefox | plays 4K60 H.264 in the hardware decoder at 20% of one core |
| Chromium | decodes in software by default. With the hardware decoder on, Fedora's build drops 4 of 5 frames at 60 fps, because it asks for too few picture buffers. With 4 more it plays 4K60 with 2% dropped at 25% of one core: [fedora-aurora#1139](https://github.com/aurora-silicon/fedora-aurora/issues/1139) |
| Shader cache in containers | a cache folder mounted read-only is ignored without a message. Mesa's single-file cache works: `MESA_DISK_CACHE_SINGLE_FILE=1` with `MESA_DISK_CACHE_READ_ONLY_FOZ_DBS` |
| Bluetooth | LE at 1M, 2M and coded, and headset calls in LC3 super-wideband. With 7.5 ms intervals asked for, answers came after 15.0 to 15.5 ms in 14 of 14 runs; while scanning, one of two runs fell back to 45 ms, and it isn't known why |
| Zero-copy send | saves nothing over Wi-Fi: the card has no checksum offload, so the kernel copies every buffer |
| WireGuard in user space | 17.3 Gbit/s with 64 KB buffers (UDP and TUN offload), 1.3 to 1.7 Gbit/s without. Tailscale uses the same engine |
| XDP | forwards 15.8 million packets per second between two containers on one core, sender and receiver included; the bridge 4.5 million |
| Heat with the lid closed | one hour of full CPU and GPU load: battery at most 31 °C, palm rest 30 °C, chip 98 °C on average |
| Clocks | reading the time never enters the kernel; the GPU counts with the same 1 GHz counter as the CPU (the Neural Engine's was not measured) |
| `vfs_cache_pressure` | makes no difference with 128 GB: a million files stay in memory either way |

A tip for the OpenGL ES conformance tests: without `--deqp-gl-config-name=rgba8888d24s8ms0` they pick a 10-bit window with 2 bits of alpha, and 45 of the 102 advanced blending tests fail. With it all pass.

### A gate for new kernels

[`tools/m5-conformance-gate.sh`](../tools/m5-conformance-gate.sh) runs the standard test suites and compares them with a saved baseline: `v4l2-compliance` on every video engine, the kernel's self-tests (ARM64, futex, membarrier, seccomp, timers), 1,608 tests of the Vulkan CTS, vkmark and the kernel log. It takes about 20 minutes and says `GATE OPEN` or `GATE CLOSED`. Building it, and repeating the BPF tests, found three small bugs:

- The JPEG decoder reported a padded area outside its own bounds: [linux#7892](https://github.com/aurora-silicon/linux/pull/7892)
- Three BPF tests always fail on ARM64: [linux#7893](https://github.com/aurora-silicon/linux/pull/7893)
- A futex test script starts itself without end if its subfolder wasn't built: [linux#7899](https://github.com/aurora-silicon/linux/pull/7899)

## Neural Engine (H17, `ane_t6021`)

`/dev/accel/accel0` probes as accel/ane ABI 3, chip family 17. The packaged
`omarchy-ane` userspace has no fixtures for this chip, so the test uses
[`vane`](https://github.com/aurora-silicon/vane) at `f5eba5db076e`. Its
compiler (Lean 4.35.0) compiled six of its reference FP16 ONNX models for
`h17` on an x86 build host, and its simulator wrote the expected output for a
fixed random input. The statically linked arm64 `vane-runner` then ran each
compiled chain on the M5 Max: 2 warm-up runs, then 20 timed runs, with
`--max-ulp 0` (no tolerance), on the package kernel
`7.3.0-78.fc45.aurora`. All six programs pass `vane validate --check-tasks`
(1 to 39 tasks each).

| Model | Output vs simulator | Repeatable over 20 runs | Median latency | p95 |
|---|---|---|---:|---:|
| ReLU | byte-identical | yes | 0.129 ms | 0.199 ms |
| MobileNet V3 (compact) | byte-identical | yes | 0.160 ms | 0.196 ms |
| Inception (compact) | byte-identical | yes | 0.181 ms | 0.200 ms |
| MobileNet V2 (compact) | byte-identical | yes | 0.180 ms | 0.209 ms |
| ResNet-18 (compact) | byte-identical | yes | 0.148 ms | 0.199 ms |
| DnCNN-20 | byte-identical | yes | 0.154 ms | 0.196 ms |

`journalctl -k -p warning` has no entries for the run window; the driver
logged only its normal `H17 LOAD`, `CREATE` and `TERMINATE and UNLOAD`
lines (27). These are small
reference models, so the latencies mostly measure the submit path rather than
ANE throughput. Reported upstream in
[vane#213](https://github.com/aurora-silicon/vane/issues/213). Raw results are in
[`j714c-ane-vane-20261221.tsv`](../data/bench/j714c-ane-vane-20261221.tsv).

### A larger model: Qwen2.5-0.5B-Instruct

`vane`'s LLM exporter (same commit) built `Qwen/Qwen2.5-0.5B-Instruct` with its
published M12 recipe: 24 layers, INT8 attention, INT4 (MSE-clipped) FFN with 16
layers kept at INT8, INT4 `lm_head`, 512-token context, 32-token prefill blocks.
That is 54 chains, 6,940 H17 tasks and 655 MiB of compiled programs, every one
of which passes `vane validate --check-tasks`. The statically linked arm64
`vane-llm` ran it on the M5 Max (kernel `7.3.0-78.fc45.aurora`).

**Hardware against the simulator.** Seven real-weight chains were fed
random FP16 inputs (no NaN, no -0.0) and compared at `--max-ulp 0` with
`vane sim-hwx` on the same bytes:

- the first, a middle and the last decode layer;
- a prefill block;
- the final norm;
- two of the five vocabulary chunks.

Each chain ran 2 warm-up and 20 timed runs, in both copy and in-place mode.
All 14 runs are byte-identical to the simulator (3.74 MB of output per mode)
and repeatable. A decode layer takes 0.59–0.67 ms and a 32,768-entry
vocabulary chunk 0.54–0.58 ms. The kernel logged no warnings.

**Generation.** Three prompts, three greedy runs each, up to 128 tokens, on an
idle machine:

| Build | Decode | Per token | Same text on every run |
|---|---:|---|---|
| M12 (INT4 FFN + INT8) | 41.2–44.6 tok/s (median 43.6) | 22.4–24.3 ms: decoder layers 18.8–19.4, `lm_head` 3.0–3.2 | yes |
| Full INT8 (`--quant int8`) | 38.7–39.3 tok/s | 25.4–25.9 ms: decoder layers 19.1–19.3, `lm_head` 5.6–5.8 | (one run each) |

Prefill:

- A full 32-token prefill block takes 22.5 ms of ANE time, about 1,420 tok/s.
- Shorter prompts, and the tokens left over after the last full block, go
  through the decode path one token at a time.

The full INT8 build is larger than vane's documented ~384 MiB resident limit
for H17: 475 MiB of decode, norm and `lm_head` programs. It ran with
`--stream-decode` and reported no swap time.

For comparison, vane's README gives these figures for the same builds on its
H17 reference machine:

- M12: 23.6–26.6 tok/s.
- Full INT8: 2.0–2.2 tok/s, because there the vocabulary chunks are swapped in
  on every token.

**Accuracy against the original model.** These runs fed the same prompt token
IDs to Hugging Face Transformers running the original FP32 weights on a CPU.

| Build | First-step logit cosine vs FP32 | Top-1 same | Tokens identical before the first difference |
|---|---|---|---|
| M12 | 0.986 / 0.926 / 0.960 | 2 of 3 | 5 / 14 / 0 |
| Full INT8 | 0.9994 / 0.9941 / 0.9949 | 2 of 3 | 18 / all 128 / 0 |

These gaps come from the model's weight quantization and FP16 arithmetic. The
ANE adds nothing to them, because its output is byte-identical to the
simulator's. vane reports cosine 0.986 for M12 on its own prompt.

On the third prompt both builds start with "The first ten…" while FP32 starts
with "1. Mercury". In this case all of the FP32 top 5 are in the ANE top 5.

All three builds give coherent answers. The 0.5B model invents some facts
even in FP32: its explanation of the blue sky includes water vapour absorbing
red light.

Raw results:

- [`j714c-ane-qwen25-chains-20261221.tsv`](../data/bench/j714c-ane-qwen25-chains-20261221.tsv)
- [`j714c-ane-qwen25-generate-20261221.tsv`](../data/bench/j714c-ane-qwen25-generate-20261221.tsv)
- [`j714c-ane-qwen25-accuracy-20261221.tsv`](../data/bench/j714c-ane-qwen25-accuracy-20261221.tsv)

Scripts:

- [`vane-llm.sh`](../tools/bench/vane-llm.sh): build steps and the verify,
  bench and logits runs.
- [`vane_llm_ref.py`](../tools/bench/vane_llm_ref.py): random inputs and
  simulator expectations.
- [`vane_llm_hf_compare.py`](../tools/bench/vane_llm_hf_compare.py): the
  FP32 comparison.

### Many programs in turn: Kokoro-82M

[Kokoro-82M](https://huggingface.co/onnx-community/Kokoro-82M-v1.0-ONNX) is a speech model that `vane` splits into 57 programs. Expected outputs come from `vane sim-hwx` through [`vane_chain_ref.py`](../tools/bench/vane_chain_ref.py), which follows chains of several stages.

- All 73 outputs (65,287,040 bytes) are byte-identical, copy and in-place, over 2,280 runs.
- The 50 vocoder programs take 172 ms for 1.2 s of audio, all 57 take 181 ms (sum of medians).

It also found a kernel bug. Loading different programs one after another makes 8 to 10 of every 57 loads time out after 3 s, and after five in a minute the Neural Engine refuses all work until reboot. The firmware asserts when a program's code sits at an address where it read other bytes before. Repeating one program never fails, a pause of 2.6 s avoids it (the engine powers down), and never reusing an address avoids it. Fix with a KUnit test: [linux#7437](https://github.com/aurora-silicon/linux/pull/7437), 1,425 of 1,425 loads pass with it. Results: [vane#217](https://github.com/aurora-silicon/vane/pull/217).

## Fourth round: test kernels, builds, tools

2026-12-23, daytime. All rows are in [one TSV](../data/functional/j714c-fourth-round-20261223.tsv); the findings:

| Area | Result |
|---|---|
| Options that the package kernel lacks | HID-BPF, XFS online repair, compressed modules and an early watchdog warning work on a test kernel and cost nothing measurable ([costs](../data/bench/j714c-kernel-options-20261223.tsv)) |
| ThinLTO | builds and runs, and brings nothing |
| MagSafe light | Linux can switch it through the SMC; a driver is ready, somebody has to look at the plug first |
| Reproducible builds | kernel, aura and Mesa come out bit for bit the same: [`tools/repro`](../tools/repro) |
| Finding a bad commit | [`scripts/m5-bisect-ci.py`](../scripts/m5-bisect-ci.py) builds, tries and bisects Mesa without installing it, and kernels with one-time starts |
| `memcpy` | glibc is already as good as a hand-written loop. The SME2 unit copies four times as fast for one core, but the cores of a cluster share it: with six cores glibc reaches 613 GB/s and SME2 222 ([numbers](../data/bench/j714c-memcpy-20261223.txt)) |
| Memory allocators | with 18 threads jemalloc is 3.8 times and mimalloc 2.5 times as fast as glibc |
| `-mcpu=apple-m5` | no gain over generic code in six programs ([numbers](../data/bench/j714c-compiler-20261223.txt)) |
| Device tree | of the 189 devices with registers in Apple's tree, Linux's tree has 182; interrupts agree for all 99 that have one ([report](../data/audit/j714c-device-tree-20261223.txt), [`tools/adt`](../tools/adt)) |
| Idle | the CPUs sleep 98 to 99.8% of the time at the login screen, 2.1 to 2.4 W for the whole Mac |

## Fifth round: clock, video, sensors

2026-12-23, afternoon.

| Area | Result |
|---|---|
| Clock | A thread that has only had light work needs 140 to 170 ms to reach full speed. With `busy_boost_us=250` it takes 4 to 8 ms, and Speedometer 3.1 goes from 29 to 51 points for 16% more energy per run. Idle and video playback cost the same ([numbers](../data/functional/j714c-clock-ramp-20261223.txt), [setting](../tools/tuning), [linux#7962](https://github.com/aurora-silicon/linux/issues/7962)) |
| Second video encoder | It was off in the device tree. With both on, 4K encodes at 143 instead of 71 frames/s in two streams, with identical output, also after a deep sleep. Merged as [linux#7966](https://github.com/aurora-silicon/linux/pull/7966) ([numbers](../data/functional/j714c-fifth-round-20261223.txt)) |
| Regulator sensors | 130 more voltages, currents and powers in `sensors`, mapped to GPU, memory, SoC and CPU by load. Merged as [linux#7952](https://github.com/aurora-silicon/linux/pull/7952) |
| Deep sleep | 8 GB of memory and a 1 GB file have the same checksum afterwards |
| Chromium | Google's build (with PGO and ThinLTO) is 6.7% faster than Fedora's in Speedometer, at full clock. At the default clock the difference disappears |
| Finding a bad commit | Four branches together, one of them bad on purpose: the runner needed four starts, named the right one and put the Mac back on its installed kernel |
| Debug kernels | KASAN, lockdep and UBSAN run on this Mac with every driver. The first start found two kernel bugs ([linux#7954](https://github.com/aurora-silicon/linux/issues/7954), [linux#7975](https://github.com/aurora-silicon/linux/pull/7975)). `kernel/configs/debug.config` is too big for this Mac: the boot loader confines kernel code to 128 MB. [`configs/m5-debug.config`](../configs/m5-debug.config) fits (83 + 21 MB; system calls are 4 times slower), [`configs/m5-prod.config`](../configs/m5-prod.config) is the everyday profile, and [`scripts/m5dev_kernel.sh`](../scripts/m5dev_kernel.sh) refuses a kernel that doesn't |

## Sixth round: proof, a stutter, a second ProRes engine

2026-12-23, evening. Raw output: [`j714c-sixth-round-20261223.txt`](../data/functional/j714c-sixth-round-20261223.txt).

| Area | Result |
|---|---|
| GPU stutter | A program that draws little stuttered every 5.1 s: one frame took 5 to 15 ms instead of 0.8 ms. The driver freed the memory of an unused second render graph and the next job made it again. Fixed in [linux#7993](https://github.com/aurora-silicon/linux/pull/7993), merged. The test is [`gpu-wake.c`](../tools/bench/gpu-wake.c) |
| GPU memory | After compute jobs with much private memory a program kept about 980 MB for as long as small jobs went on. Now it goes back after 5 to 11 s, in 8 of 8 runs, for one small job of 5 to 8 ms. Merged as [linux#8038](https://github.com/aurora-silicon/linux/pull/8038) |
| Many OpenGL contexts | From about 14 contexts in one program on, work got lost with "No space left on device". With [linux#8054](https://github.com/aurora-silicon/linux/pull/8054) 8 to 24 contexts are clean |
| Deep sleep under GPU load | With 6 or more contexts that draw without a pause, the Mac stayed awake (0 of 12 on 7.3). With [linux#8055](https://github.com/aurora-silicon/linux/pull/8055) 27 of 27 sleeps work, and every picture is right afterwards. Raw output for these three rows: [`j714c-gpu-contexts-sleep-20261223.txt`](../data/functional/j714c-gpu-contexts-sleep-20261223.txt) |
| Second ProRes engine | It runs, with the same bytes as the first one, also after a deep sleep: 1,618 instead of 808 frames/s in 4K 422 HQ with two jobs. [linux#7991](https://github.com/aurora-silicon/linux/pull/7991) is merged, [aurora-installer#777](https://github.com/aurora-silicon/aurora-installer/pull/777) makes its start-up file |
| Battery cells | The voltage of each cell is in `sensors`, and the three add up to the pack within 1 mV. Merged as [linux#7990](https://github.com/aurora-silicon/linux/pull/7990) |
| Fans | At constant full load they swing between 3,800 and 7,750 rpm every 10 s. With [linux#7658](https://github.com/aurora-silicon/linux/pull/7658) they stay between 6,700 and 7,800 |
| Antialiasing | 4x MSAA with a colour resolve stays in tile memory (4.4 MB written per 4096x4096 frame, 93 MB when the samples are kept). A depth resolve doesn't: [mesa#4130](https://github.com/aurora-silicon/mesa/issues/4130) |
| Register spills | 187 of 19,832 shaders from ten groups of the conformance tests spill (0.9%) |
| Speech and language models | whisper.cpp turns 110 s of speech into text in 1.3 s on the GPU (50 s on the CPU). Llama 3.3 70B (42.5 GB) reads 138 and writes 11.7 tokens/s. Both give the same text as the CPU. Fedora's `llama-cpp` has no Vulkan part, so build it yourself |
| SSD | 12.4 GB/s of writes for 75 s until the temperature settled at 69 °C, without throttling and with the fans off. Btrfs checks 12.8 GB/s of data in memory with crc32c, 10.9 with xxhash, 14.4 with sha256 and 8.6 with blake2b (median of 3 on a 7.4 test kernel; single runs on 7.3.0-80 had given 18.0, 18.0, 15.9 and 8.6). Random reads end at about 357,000/s at any queue depth |
| Built-in panel | It shows a frame at the next 4.17 ms step, with adaptive refresh on and off. Measured with [`kms-frame-times.c`](../tools/bench/kms-frame-times.c) |
| Memory | 24 GB have the same checksum after a deep sleep. Nothing survives a restart |
| Settings without a gain | `teo` instead of `menu`, `init_on_alloc=0`, `io.cost`, the XFS extent size hint and a longer NVMe flush interval. They stay at their defaults |

## Still owed

- The four Vulkan CTS failures that reproduce on their own are fixed upstream
  (mesa#3441, mesa#3451, mesa#3447, mesa#3444). All 14 cases pass on this Mac
  with Aurora's CI build of `aurora-wip` at 9ae6f716b9, 3 runs each, and still
  fail with the 27.0.0-13 package. Still to do: a full re-run of the conformance
  suite on that build, to look for regressions, and again once the fixes reach a
  Mesa package.
- The JPEG fix in a package kernel (#7243 is in `main`, not in 7.3.0-80).
- ANE models larger than 0.5B parameters (for example vane's Qwen3-1.7B
  recipe), and how much ANE memory the M5 Max can keep resident.
