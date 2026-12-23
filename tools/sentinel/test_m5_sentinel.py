#!/usr/bin/python3
"""Tests for m5-sentinel: python3 -m unittest, in this folder."""
import importlib.util
import json
import os
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("sentinel", os.path.join(os.path.dirname(__file__), "m5-sentinel.py"))
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)


class FakeHost(s.Host):
    """A folder in place of / and fixed answers in place of commands."""

    def __init__(self, root, answers=None, free=0.5):
        super().__init__(root)
        self.answers, self.free = answers or {}, free

    def put(self, path, text):
        full = os.path.join(self.root, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as f:
            f.write(f"{text}\n")

    def run(self, *cmd):
        return next((out for start, out in self.answers.items() if " ".join(cmd).startswith(start)), None)

    def free_share(self):
        return self.free


def journal(*messages, priority=4):
    return "\n".join(json.dumps({"__CURSOR": f"c{i}", "PRIORITY": str(priority), "MESSAGE": m})
                     for i, m in enumerate(messages))


class Sentinel(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.host = FakeHost(folder.name)

    def alarms(self, old=None):
        self.state = s.run_checks(self.host, old or {})
        return self.state["alarms"]

    def test_nothing_to_read_is_no_alarm(self):
        self.assertEqual(self.alarms(), {})

    def test_failed_unit(self):
        self.host.answers["systemctl list-units"] = "foo.service loaded failed failed Foo\n"
        self.assertEqual(self.alarms(), {"unit:foo.service": "foo.service failed"})

    def test_empty_service_list_is_an_alarm(self):
        self.host.answers["systemctl list-units --state=active"] = ""
        self.assertEqual(list(self.alarms()), ["units"])

    def test_watched_service(self):
        for state, count in (("LoadState=loaded\nActiveState=active", 0), ("LoadState=not-found\nActiveState=inactive", 0),
                             ("LoadState=loaded\nActiveState=inactive", 1)):
            self.host.answers["systemctl show"] = state
            # right after a start the service is not up yet, so one check is no alarm
            self.assertEqual(self.alarms(), {}, state)
            self.assertEqual(len(self.alarms(self.state)), count, state)
        self.host.answers["systemctl show"] = "LoadState=loaded\nActiveState=active"
        self.assertEqual(self.alarms(self.state), {})

    def test_cpus(self):
        self.host.put("sys/devices/system/cpu/present", "0-17")
        self.host.put("sys/devices/system/cpu/online", "0-17")
        self.assertEqual(self.alarms(), {})
        self.host.put("sys/devices/system/cpu/online", "0-5,8")
        self.assertEqual(self.alarms(), {"cpus": "only 7 of 18 CPUs are online"})

    def test_kernel_loop(self):
        # What a broken Thunderbolt link wrote for 15 hours before a machine froze.
        lines = [f"pcieport 0000:03:02.{i % 8}: AER: Correctable error message received from 0000:03:0{i}.0" for i in range(8)]
        self.host.answers["journalctl"] = journal(*lines[:7])
        self.assertEqual(self.alarms(), {})
        self.host.answers["journalctl"] = journal(*lines)
        self.assertIn("8 times", self.alarms()["kernel-loop"])
        self.assertEqual(self.state["cursor"], "c7")
        self.host.answers["journalctl"] = journal(*lines, priority=6)
        self.assertEqual(self.alarms(), {})

    def test_cursor_is_used_and_kept(self):
        self.host.answers["journalctl -k -b -o json --output-fields=MESSAGE,PRIORITY --no-pager --after-cursor=c5"] = ""
        self.alarms({"cursor": "c5"})
        self.assertEqual(self.state["cursor"], "c5")

    def test_new_boot_starts_again(self):
        self.host.put("proc/sys/kernel/random/boot_id", "two")
        self.host.answers["journalctl -k -b -o json --output-fields=MESSAGE,PRIORITY --no-pager --since"] = ""
        self.alarms({"boot": "one", "cursor": "c5", "hot_runs": 2})
        self.assertEqual((self.state["boot"], self.state["cursor"], self.state["hot_runs"]), ("two", None, 0))

    def test_lost_cursor_starts_again(self):
        self.alarms({"cursor": "gone"})
        self.assertNotIn("cursor", self.state)

    def test_iommu_fault(self):
        self.host.answers["journalctl"] = journal("apple-dart 2a1.iommu: translation fault: status:0x80000001")
        self.assertIn("iommu-fault", self.alarms())

    def test_pcie_counts_only_new_errors(self):
        path = "sys/bus/pci/devices/0000:00:01.0/aer_dev_correctable"
        self.host.put(path, "RxErr 5\nTOTAL_ERR_COR 5")
        self.assertEqual(self.alarms(), {})
        self.assertEqual(self.alarms(self.state), {})
        old = self.state
        self.host.put(path, "RxErr 7\nTOTAL_ERR_COR 7")
        self.assertEqual(self.alarms(old), {"pcie:0000:00:01.0:correctable": "2 new PCIe errors (0000:00:01.0 correctable)"})

    def test_heat_needs_three_runs_without_a_fan(self):
        self.host.put("sys/class/hwmon/hwmon4/name", "macsmc_soc_die")
        self.host.put("sys/class/hwmon/hwmon4/temp1_input", 101000)
        self.host.put("sys/class/hwmon/hwmon3/fan1_input", 0)
        self.assertEqual(self.alarms(), {})
        self.assertEqual(self.alarms(self.state), {})
        self.assertEqual(self.alarms(self.state), {"heat": "101 C and no fan is turning"})
        self.host.put("sys/class/hwmon/hwmon3/fan1_input", 2300)
        self.assertEqual(self.alarms(self.state), {})

    def test_hot_battery(self):
        for tenths, count in ((311, 0), (449, 0), (450, 1)):
            self.host.put("sys/class/power_supply/macsmc-battery/type", "Battery")
            self.host.put("sys/class/power_supply/macsmc-battery/temp", tenths)
            self.assertEqual(len(self.alarms()), count, tenths)

    def test_charge_limit(self):
        base = "sys/class/power_supply/macsmc-battery/"
        for limit, level, status, count in ((80, 90, "Charging", 1), (80, 90, "Not charging", 0), (80, 81, "Charging", 0),
                                            (100, 99, "Charging", 0)):
            for name, value in (("charge_control_end_threshold", limit), ("capacity", level), ("status", status)):
                self.host.put(base + name, value)
            self.assertEqual(len(self.alarms()), count, (limit, level, status))

    def test_disks(self):
        self.host.put("dev/nvme0", "")
        self.host.put("sys/fs/btrfs/x/devinfo/1/error_stats", "write_errs 0\ncorruption_errs 3")
        self.host.answers["nvme"] = json.dumps({"critical_warning": 1, "media_errors": 0})
        self.host.free = 0.01
        self.assertEqual(set(self.alarms()), {"ssd:nvme0", "btrfs", "disk-full"})

    def test_memory(self):
        self.host.put("sys/devices/system/edac/mc/mc0/ue_count", 0)
        self.host.put("proc/meminfo", "MemTotal: 1 kB\nHardwareCorrupted:     0 kB")
        self.assertEqual(self.alarms(), {})
        self.host.put("sys/devices/system/edac/mc/mc0/ue_count", 2)
        self.host.put("proc/meminfo", "HardwareCorrupted:    32 kB")
        self.assertEqual(set(self.alarms()), {"memory:mc0", "memory-bad"})

    def test_unexpected_file_changes(self):
        self.assertEqual(dict(s.check_files(self.host, {}, {})), {})
        self.host.put("var/lib/m5-events/files", "1 /boot/a was written by cp\n2 /boot/b was deleted by rm")
        self.assertEqual(dict(s.check_files(self.host, {}, {})), {
            "files": "2 unexpected changes of boot files, last: 2 /boot/b was deleted by rm (m5-events list)"})

    def test_tailscale(self):
        def check(state, online, old):
            self.host.answers["tailscale"] = json.dumps({"BackendState": state, "Self": {"Online": online}})
            new = {}
            return len(list(s.check_tailscale(self.host, old, new))), new

        self.assertEqual(check("Running", True, {})[0], 0)
        # right after a start Tailscale is not up yet, so one failed check is no alarm
        for state in ("NoState", "Running", "Stopped"):
            count, old = check(state, False, {})
            self.assertEqual(count, 0, state)
            self.assertEqual(check(state, False, old)[0], 1, state)
            self.assertEqual(check("Running", True, old), (0, {"offline_runs": 0}))

    def test_status(self):
        self.assertEqual(s.status({}, 1000), (["no check has run yet"], 3))
        self.assertEqual(s.status({"time": 1000, "alarms": {}}, 1060), (["no alarms"], 0))
        self.assertEqual(s.status({"time": 1000, "alarms": {"a": "A"}}, 1060), (["A"], 1))
        self.assertEqual(s.status({"time": 1000, "alarms": {}}, 1600), (["the last check was 10 minutes ago"], 3))

    def test_broken_check_is_reported(self):
        self.host.put("dev/nvme0", "")
        self.host.answers["nvme"] = "not json"
        self.assertEqual(list(self.alarms()), ["check:check_disks"])

    def test_changes(self):
        old, new = {"alarms": {"a": "A", "b": "B"}}, {"alarms": {"b": "B", "c": "C"}}
        self.assertEqual(s.changes(old, new), [("raised", "c", "C"), ("cleared", "a", "A")])
        self.assertEqual(s.changes({}, {"alarms": {}}), [])

    def test_state_file(self):
        path = os.path.join(self.host.root, "lib/state.json")
        self.assertEqual(s.load(path), {})
        s.save(path, {"alarms": {}})
        self.assertEqual(s.load(path), {"alarms": {}})
        with open(path, "w", encoding="utf-8") as f:
            f.write("{broken")
        self.assertEqual(s.load(path), {})


if __name__ == "__main__":
    unittest.main()
