# m5-events

Writes down two things at the moment they happen, and sleeps in between:

- **Throttling.** The kernel slows the CPUs down because the chip is hot: which cluster, how far, and every sensor at that moment. Steps that follow within ten seconds are counted, so 159 steps under full load became 10 entries.
- **Boot files.** Something changes `/boot`, the EFI partition, `/etc/systemd` or the firmware that comes from macOS: which file, and which program did it. A small eBPF program remembers the names of programs that end at once, such as `cp`.

```
sudo ./install.sh                       # service m5-events
m5-events list                          # changes that no update tool made
sudo m5-events clear                    # forget them
journalctl -t m5-events                 # everything
journalctl -a -t m5-events -o json THROTTLE=step    # with the sensors (field SENSORS, about 370 values)
sudo ./install.sh remove
```

`m5-sentinel` turns the list into an alarm. This is a witness, not a guard: root can stop it, and it doesn't undo anything. Changes by `dnf`, `rpm`, `dracut`, `update-aura` and the GRUB tools are logged but raise no alarm.

It uses thermal events over netlink and fanotify, so it runs on other machines with kernel 6.8 or newer too. The names of finished programs need `clang`, `bpftool` and `libbpf-devel` when installing.

The daemon runs without `CAP_SYS_ADMIN`: a short step before it sets the watches up and hands them over through systemd. The kernel program is loaded with `CAP_BPF` and `CAP_PERFMON`, and writes the end of every program into a ring buffer, in order. The daemon reads it when it needs a name, or when it is half full.
