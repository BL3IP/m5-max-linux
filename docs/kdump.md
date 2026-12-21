# Crash dumps (kdump) on J714c

kdump works on this Mac with two changes that are not in a package kernel yet:
`CRASH_DUMP` (off in the 7.3.0-80 package config, turned on by
[fedora-aurora#1027](https://github.com/aurora-silicon/fedora-aurora/pull/1027)) and
the crash-kernel fix in [linux#7330](https://github.com/aurora-silicon/linux/pull/7330)
(merged into Aurora `main` on 2026-12-21 as a09aaf6da423; the package kernel is pinned
to an older 7.3 commit, so it arrives with a later pin). With both, a forced panic saves
a full vmcore and the Mac boots again by itself about half a minute later.

The 7.3.0-81 test package from #1027 (`CRASH_DUMP` on, without the fix) boots as the
default kernel with kdump active: 576 MB reserved, `kexec_crash_loaded` 1, the kdump
initramfs built. It was not crashed, because without #7330 its crash kernel stops at the
display DART.

## The problem

With `CRASH_DUMP` on (Aurora `main` at 738ec11641a1) and `aurora-platform-kdump`
installed, `kdump.service` reports the crash kernel as loaded. But after
`echo c > /proc/sysrq-trigger` nothing was saved, and the Mac only came back
after about 3 minutes (183 s and 197 s from the trigger to SSH), when the
hardware watchdog reset it.

Cause ([linux#7326](https://github.com/aurora-silicon/linux/issues/7326)): about
7 s after boot, the display driver powers the idle USB-C display processors
(`302e00000.dcp`, `306e00000.dcp` and `392e00000.dcp`) off. It does this through
the display power controller, not through the kernel's generic power domains.
Their DART (IOMMU) nodes name no power domain, so the crash kernel, which starts
in that state, cannot know they are off or turn them back on. It probes every
DART at boot, and its probe of `392340000.iommu`, the firmware DART of the first
powered-down processor, never finishes. The HDMI processor stays on, and its
DARTs probe normally.

How it was found: a debug build of the crash kernel re-armed the hardware
watchdog with a different deadline at each step, so the time of the reset said
where it stopped. That narrowed it to the DART driver, then to that one DART,
then to the start of its register reads. The cause was confirmed in both
directions:
- skipping the six USB-C display DARTs saved a dump;
- so did blacklisting the display driver, so nothing was powered down, without
  skipping anything.

## The fix

[linux#7330](https://github.com/aurora-silicon/linux/pull/7330): a crash kernel
does not probe a DART whose consumers are all display processors. It recognises
display processors by the node name `dcp`, which covers internal and external
ones on every Apple SoC, including the ones without a generic compatible. It also
counts their child nodes and the display subsystem. A crash kernel drives no
display, so nothing is lost. On this Mac that is 10 DARTs, two for each of the
five display processors. A normal boot does not change.

## Results (2026-12-21)

| Kernel | Saved | Back after the panic |
|---|---|---|
| `main` 738ec11641a1 + `CRASH_DUMP` (before) | nothing | about 3 min (watchdog reset) |
| #7330 at 15dd6987a765 + `CRASH_DUMP`, run 1 (panic on CPU 6, handed to CPU 0) | vmcore 297 MB, `vmcore-dmesg.txt`, `kexec-dmesg.log` | 31.7 s |
| #7330 at 15dd6987a765 + `CRASH_DUMP`, run 2 (panic on CPU 0) | vmcore 299 MB, `vmcore-dmesg.txt`, `kexec-dmesg.log` | 35.5 s |

In both runs the three USB-C display processors had been powered off (the
`dcpext idle: powered off` lines are in each vmcore's own log). The crash kernel
logged `crash kernel: leaving a display DART alone` for the 10 display DARTs,
then `saving vmcore complete`. `makedumpfile --dump-dmesg` reads the panicked
kernel's log back out of the vmcore.

A normal boot of the same kernel matches 7.3.0-80: the same 37 DARTs bound,
0 kernel error lines, 0 failed units, and the panel on.

Settings: `crashkernel=2G-4G:256M,4G-64G:320M,64G-:576M` (from
`aurora-platform-kdump` 44-88, so 576 MB is reserved on this 128 GB Mac),
kdump-utils 1.0.61, kexec-tools 2.0.32 and makedumpfile 1.8.0, with the default
`/etc/sysconfig/kdump`.

## Reproduce

This crashes the Mac on purpose. Save your work first.

```sh
# on the Mac, first: adds crashkernel= to the installed kernels' boot entries
sudo dnf install aurora-platform-kdump

# on the build host: Aurora main (it has #7330), CRASH_DUMP on
M5=user@mac KFRAG=$PWD/data/kdump.config scripts/m5dev_kernel.sh build origin/main
M5=user@mac scripts/m5dev_kernel.sh deploy   # copies the running entry's options, crashkernel= included
M5=user@mac scripts/m5dev_kernel.sh boot     # one-shot; the package kernel stays the default

# on the Mac, in the dev kernel
systemctl is-active kdump; cat /sys/kernel/kexec_crash_loaded    # active, 1
sync; sudo systemd-run --on-active=5 /bin/sh -c 'sync; echo c > /proc/sysrq-trigger'

# once it is back (in the default kernel)
sudo ls /var/crash/*/                        # vmcore, vmcore-dmesg.txt, kexec-dmesg.log
sudo makedumpfile --dump-dmesg /var/crash/<dir>/vmcore panic-dmesg.txt
```

Remove the dev kernel afterwards with `scripts/m5dev_kernel.sh remove <krel>`
(this also deletes its kdump initramfs).
