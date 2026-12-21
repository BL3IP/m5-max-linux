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
