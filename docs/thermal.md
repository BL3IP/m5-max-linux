# J714c CPU thermal: fans stay at minimum under CPU load

Tracked upstream in [aurora-silicon/linux#7194](https://github.com/aurora-silicon/linux/issues/7194).

**Status:** fixed in Aurora's `main` by [aurora-silicon/linux#7262](https://github.com/aurora-silicon/linux/pull/7262) and verified on this Mac on 2026-12-21 ([below](#with-the-fix-main-with-7262)). The release-80 package kernel (linux 14684aee7579) predates both #7205 and #7262, so the fix needs the next package kernel.

## Test

`tools/thermlog.sh 180`: `stress-ng --cpu 18 --cpu-method matrixprod` for 180 s (stress-ng 0.22.02), sampling about every 6 s. Kernel 7.3.0-78.fc45.aurora, `balanced` profile, AC power, lid open. Means are over t = 20–180 s.

| Run | Data | SoC °C (range / mean) | System W | M MHz | P MHz | fan1 rpm |
|---|---|---|---:|---:|---:|---:|
| Installed DT | [csv](../data/thermal/j714c-baseline-balanced-20261220.csv) | 94–106 / 98.5 | 45.6 | 2112 | 3498 | 2593 |
| DT with `apple,fan-manual-control` + fan guard, fans left to the SMC | [csv](../data/thermal/j714c-fanguard-dt-balanced-20261220.csv) | 93–106 / 98.8 | 44.6 | 2036 | 3438 | 2775 |
| Same DT, both fans held at `fanX_max` (7826 rpm) | [csv](../data/thermal/j714c-fans-at-max-balanced-20261220.csv) | 93–107 / 98.3 | **57.6** | **2637** | **3820** | 7825 |

At full airflow the CPU sustains about **26% more power** at the same 100 °C passive trip: M clusters +25%, P cluster +9%.

## Compared with macOS 27.2 on the same Mac

Same load (stress-ng 0.22.03 from Homebrew). TCMb, fans and system power (PSTR) come from the SMC via [`tools/smcread.c`](../tools/smcread.c); clocks come from `powermetrics`. Data: [csv](../data/thermal/j714c-macos-27.2-load-20261220.csv), [powermetrics](../data/thermal/j714c-macos-27.2-powermetrics-cpu-20261220.txt).

| | macOS 27.2 | Linux, fans to SMC | Linux, fans at max |
|---|---:|---:|---:|
| TCMb mean °C | 108.5 | 98.5 | 98.3 |
| fan1 / fan2 rpm | 4593 / 4958 | 2593 / 2767 | 7825 / 7826 |
| System power, W | 73.9 | 45.6 | 57.6 |
| M clusters MHz | ~3960 | 2112 | 2637 |
| P cluster MHz | 3206 | 3498 | 3820 |

macOS ramps the fans to about 65% of maximum within ~75 s and holds TCMb at 106–111 °C, about 8 °C above Linux's 100 °C passive trip.

Throughput within Linux (same binary; bogo-ops don't compare across OSes): fans to SMC 1440 and 1377 ops/s, fans at max **1714 ops/s (+22%)**.

## With the fix: `main` with #7262

Kernel built from Aurora's `main` at 384076395996 (7.4.0, includes #7205 and #7262) with the Mac's running config, and `main`'s `t6050-j714c.dtb` booted through an aura-try trial. Same `thermlog.sh 180` load, `balanced`, nothing written to the fans. Data: [load](../data/thermal/j714c-main-fan-cooling-balanced-20261221.csv), [fan zone and cooling state](../data/thermal/j714c-main-fan-cooling-zone-20261221.csv), [idle](../data/thermal/j714c-main-idle-20261221.csv).

| Run | SoC °C (range / mean) | System W | M MHz | P MHz | fan1 / fan2 rpm |
|---|---|---:|---:|---:|---:|
| 7.3.0-78, installed DT | 94–106 / 98.5 | 45.6 | 2112 | 3498 | 2593 / 2767 |
| 7.3.0-78, both fans held at max by hand | 93–107 / 98.3 | 57.6 | 2637 | 3820 | 7825 / 7826 |
| **`main` with #7262, automatic** | 91–107 / 98.3 | **63.7** | **2918** | **3957** | 7828 / 7827 |
| macOS 27.2 (TCMb) | 105.5–110.7 / 108.5 | 73.9 | ~3960 | 3206 | 4593 / 4958 |

- The kernel registers a `macsmc_fans` thermal zone (`step_wise`) and a `macsmc-fans` cooling device with 10 states, and `fan{1,2}_target` become writable (0644).
- Idle for 4 minutes before the load: SoC 40–41 °C, cooling state 0, both fans off, 5.3–5.9 W.
- Under load, by t ≈ 10 s the cooling device is at state 10 and both fans are at 7826 rpm. The fan guard engaged at the same moment ("guard temperature reached, every fan at its maximum until below 80000 mC"). The die stays above the guard's 90 °C limit and the curve's 92 °C full-speed point for the whole run, so both hold the fans at maximum.
- About 4 s after the load ended, the guard released at 71 °C. The cooling device stepped down through state 1 (target 2867 rpm, minimum + 10%) to 0, and the fans were off by t ≈ 191 s.
- The CPU sustains about **40% more power** than before the fix (M clusters +38%, P cluster +13%). It is still capped by the 100 °C passive trip (cpufreq cooling state 8–11 throughout).
- The automatic run beats the hand-held run (63.7 W against 57.6 W). That gap may not come from #7262: the kernel is different (7.4 `main` against 7.3.0-78), and the run was at a different time of day, with ambient not measured.
- Compared with macOS, Linux now runs the fans at 100% instead of about 60–65%, and still sustains about 10 W less, because macOS lets TCMb settle around 108 °C.

## Why the fans don't ramp

On T6050 the only kernel owner of the fans is the `drm_aurora` M5 thermal governor. It only evaluates its fan curve while the GPU has been busy recently, and releases the fans when the GPU is idle. Under a CPU-only load nothing asks the SMC for airflow, and the SMC keeps both fans near minimum (2317 / 2502 rpm). The fans are not exposed as thermal cooling devices either, so the SoC die thermal zone cannot drive them.

## Fix plan

1. **Device tree (merged: [aurora-silicon/linux#7205](https://github.com/aurora-silicon/linux/pull/7205)):** mark both fans `apple,fan-manual-control` and give them the fan guard (TCMb + TVD* keys, 90 °C limit, 10 °C hysteresis), as on the J716s. Patch: [`patches/0001-…`](../patches/). Tested through an aura-try trial: the trial committed, the guard engaged at its limit and handed the fans back to the SMC at 66 °C.
2. **Policy (merged: [aurora-silicon/linux#7262](https://github.com/aurora-silicon/linux/pull/7262)):** `macsmc-hwmon` registers the manual-control fans as a `macsmc-fans` cooling device on a `step_wise` `macsmc_fans` zone, for any heat source. The curve runs from 65 °C (minimum + 10%) to 92 °C (maximum), and GPU fan requests are combined with it by taking the maximum. Verified above.

## Fans surge under bursty GPU load

**Status:** measured on 2026-12-21, on release 80 and on `main` at e5e36dbf075d. Not fixed on either. A fix is written and tested, see [below](#a-fix-ramp-down-slowly-and-guard-at-100-c), and waits for the maintainers' opinion in [linux#7413](https://github.com/aurora-silicon/linux/issues/7413).

A load that comes and goes within seconds, such as a run of short GPU tests, makes the fans rev up and drop again several times a minute. The table is one run of 5 minutes for each case, with the same list of 50,000 Vulkan CTS tests, 2 at a time, on the adapter. The first 20 s are left out. Logged every 0.25 s with [`tools/fanlog.sh`](../tools/fanlog.sh) and summarised with [`tools/fanstat.py`](../tools/fanstat.py). A surge is a rise of 1000 rpm or more followed by a fall of 1000 rpm or more.

| Kernel, profile | Surges per minute | fan1 rpm (mean / 5th to 95th percentile) | Time above 5000 rpm | SoC °C (mean / 95th percentile) | Data |
|---|---:|---:|---:|---:|---|
| 7.3.0-80, balanced | 5.6 | 3281 / 0 to 6643 | 21% | 91.1 / 100.3 | [csv](../data/thermal/j714c-bursty-gpu-release80-20261221.csv) |
| `main` without the `macsmc_fans` zone, balanced | 6.6 | 3882 / 2158 to 6633 | 26% | 91.8 / 100.0 | [csv](../data/thermal/j714c-bursty-gpu-main-no-fan-zone-20261221.csv) |
| `main`, balanced | 1.7 | 6006 / 0 to 7851 | 69% | 84.8 / 92.1 | [csv](../data/thermal/j714c-bursty-gpu-main-balanced-20261221.csv) |
| `main`, performance | 1.7 | 6664 / 5066 to 7844 | 100% | 83.3 / 91.7 | [csv](../data/thermal/j714c-bursty-gpu-main-performance-20261221.csv) |

All four runs finished the same number of tests.

- **Release 80:** the `drm_aurora` governor sets the fans once a second from that moment's hotspot temperature: minimum at 92 °C, maximum at 102 °C, back to the SMC below 89 °C. Nothing smooths it, so the fans follow every spike.
- **`main` without the fan zone:** the governor has a new curve for each profile, still unsmoothed. It surges as often.
- **`main`:** the `macsmc_fans` zone smooths its own rising readings, and surges are rarer but larger. The fan guard trips at 90 °C and holds the fans at maximum until the die is below 80 °C. In balanced, [#7350](https://github.com/aurora-silicon/linux/pull/7350) scales the zone's demand from 0 at 80 °C to full at 90 °C, so when the guard lets go the zone asks for nothing. The fans then drop to or near minimum, and once stopped, until the next spike trips the guard again.
- **Performance** has no such limit. There the fans never fell below 5056 rpm.

The guard limits are the ones I added for this board in [#7205](https://github.com/aurora-silicon/linux/pull/7205).

**How `main` was booted:** as a one-shot kernel with release 80's device tree, because `update-aura` would not rearm a device tree trial it had already recorded. For the last two rows a test module added the five fan properties of #7205 to the live tree, and `macsmc-hwmon` was bound again. That gave the same zone and cooling device as in the test above.

### A fix: ramp down slowly, and guard at 100 °C

[`hwmon/macsmc-fan-ramp-down`](https://github.com/BL3IP/linux/commit/59d786986fdaac906564299ce907c6ce59c3e7ed) lets every kernel fan request rise at once but fall no faster than from full speed to minimum in 30 seconds. Same load and table as above, balanced:

| Kernel | Surges per minute | fan1 mean | Time above 5000 rpm | Largest fall in 1 s | SoC °C mean | Data |
|---|---:|---:|---:|---:|---:|---|
| `main` | 1.7 | 6006 rpm | 69% | 5098 rpm | 84.8 | above |
| with the ramp | 0.6 | 7519 rpm | 98% | 416 rpm | 84.0 | [csv](../data/thermal/j714c-bursty-gpu-main-ramp-balanced-20261221.csv) |
| with the ramp, guard at 100 °C | 1.7 | 4548 rpm | 42% | 474 rpm | 88.5 | [csv](../data/thermal/j714c-bursty-gpu-main-ramp-guard100-balanced-20261221.csv) |

The ramp alone keeps the fans near full speed, because each burst over 90 °C trips the guard again. Most other Macs in the tree guard at 100 °C. With that limit the fans run slower and still never drop suddenly.

A sustained 18-core load loses nothing. Same kernel, each run after a reboot and from 44 to 45 °C: 59.6 W with the 90 °C guard ([csv](../data/thermal/j714c-cpu-load-main-ramp-guard90-cold-20261222.csv)) and 59.2 W with 100 °C ([csv](../data/thermal/j714c-cpu-load-main-ramp-guard100-cold-20261222.csv)), fans at maximum in both. A [first run](../data/thermal/j714c-cpu-load-main-ramp-guard100-20261221.csv) gave 54.4 W, but it started right after a graphics load, so it isn't comparable.

## Power modes, peak power and idle (2026-12-22, release 80)

60 s of load on all 18 cores (`stress-ng` matrixprod), each run from 47 °C ([data](../data/thermal/j714c-power-modes-20261222.tsv)). Power and temperature are means of the last 40 s.

| Mode | Power | SoC | fan1 | M cores | P cores | Speed (bogo ops/s) |
|---|---:|---:|---:|---:|---:|---:|
| performance | 46.2 W / 45.6 W | 99 °C | 2758 / 2451 rpm | 2239 / 2230 MHz | 3615 / 3602 MHz | 1738 / 1736 |
| balanced | 44.4 W / 46.1 W | 98 °C | 2388 / 2669 rpm | 2155 / 2242 MHz | 3545 / 3610 MHz | 1693 / 1710 |
| power-saver | 19.1 W | 62 °C | off | 1629 MHz | 1965 MHz | 1057 |

Performance and balanced are nearly the same here, because heat limits both. Power-saver gives 61% of the speed for about 40% of the power, with the fans off.

- **Peak:** CPU and GPU loaded together from 44 °C reach 132, 138 and 142 W in three runs. In the first two seconds a P core holds 3940 MHz or more of 4608 MHz, and the Mac doesn't reset.
- **Idle:** 2.6 W. After 90 s, the video, camera and Neural Engine blocks and the unused USB ports are powered down.
- **Not there yet:** none of the three thermal zones has a critical trip, so Linux has no emergency shutdown temperature of its own.

## Battery: "inhibit-charge" goes on charging

`charge_control_end_threshold` works: with a limit of 80 the battery stops charging at once at 93%. `charge_behaviour=inhibit-charge` does not on release 80. After the battery had been in use it charged on for five and a half minutes. The driver takes the shown charge as the limit, and that can be several percent above the real one (90% shown, 85% counted). [linux#7533](https://github.com/aurora-silicon/linux/pull/7533) fixes it: 0 mA after 5 s. Until then, set a low limit instead: `echo 10 | sudo tee /sys/class/power_supply/macsmc-battery/charge_control_end_threshold`.
