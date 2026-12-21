# J714c CPU thermal: fans stay at minimum under CPU load

Tracked upstream in [aurora-silicon/linux#7194](https://github.com/aurora-silicon/linux/issues/7194).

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

## Why the fans don't ramp

On T6050 the only kernel owner of the fans is the `drm_aurora` M5 thermal governor. It only evaluates its fan curve while the GPU has been busy recently, and releases the fans when the GPU is idle. Under a CPU-only load nothing asks the SMC for airflow, and the SMC keeps both fans near minimum (2317 / 2502 rpm). The fans are not exposed as thermal cooling devices either, so the SoC die thermal zone cannot drive them.

## Fix plan

1. **Device tree ([aurora-silicon/linux#7205](https://github.com/aurora-silicon/linux/pull/7205), tested at its head on J714c):** mark both fans `apple,fan-manual-control` and give them the fan guard (TCMb + TVD* keys, 90 °C limit, 10 °C hysteresis), as on the J716s. Patch: [`patches/0001-…`](../patches/). Tested through an aura-try trial: the trial committed, the guard engaged at its limit and handed the fans back to the SMC at 66 °C.
2. **Policy (under discussion upstream):** either register the manual-control fans as a thermal cooling device bound to `macsmc_soc_die` (works for any heat source), or keep the `drm_aurora` fan curve running on die temperature while the GPU is idle.
