# m5-sentinel

Checks a Linux machine once a minute and reports what changed. Written for a
MacBook Pro with an M5 Max; every check is skipped when its source is missing,
so it runs on other machines too. Python only, no extra packages.

It looks for:

- failed units, a stopped speaker guard (two checks in a row), CPUs that are offline
- **a kernel message that repeats itself**, and memory accesses that an IOMMU refused
- new PCIe errors, memory errors and pages taken out of use
- a chip above 95 °C while no fan turns
- charging above the charge limit; a battery of 45 °C or more
- SSD warnings, btrfs errors, a full root file system
- Tailscale without a connection
- changes of boot files that no update made, if [m5-events](../events) runs

The first bold one has a story: a Thunderbolt link that broke during a deep
sleep wrote the same PCIe errors every 17 seconds for 15 hours, until the
machine at the other end froze.

```
sudo ./install.sh            # service m5-sentinel, watched by systemd (30 s)
m5-sentinel status           # what is wrong now; exit code 1 if something is
sudo ./install.sh remove
```

On a system with SELinux and `selinux-policy-devel`, the installer also loads a
policy (`selinux/`): the service then runs in its own domain, which has no rule
for passwords, home folders, SSH keys or raw disk data.

Alarms go to the journal (`journalctl -u m5-sentinel`). If
`/etc/m5-sentinel/hook` is executable, it is called as
`hook raised|cleared <alarm> <text>`. To get a message on another machine, run
`m5-sentinel-watch user@mac` there from a user timer.

`python3 -m unittest` in this folder runs the tests. On the M5 Max a failed
unit and a message loop were reported within a minute and cleared again, a
frozen process was restarted by systemd after 35 seconds, and the message
reached a second machine after 66 seconds.
