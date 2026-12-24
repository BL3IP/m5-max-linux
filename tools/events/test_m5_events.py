"""Tests for m5-events: python3 -m unittest test_m5_events (on Linux)"""
import ctypes
import importlib.util
import json
import os
import struct
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("m5_events", os.path.join(os.path.dirname(__file__), "m5-events.py"))
ev = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ev)


def attr(kind, data):
    return struct.pack("<HH", 4 + len(data), kind) + data + bytes(-len(data) % 4)


def message(command, body, kind=20):
    return struct.pack("<IHHIIBBH", 20 + len(body), kind, 0, 0, 0, command, 1, 0) + body


class Netlink(unittest.TestCase):
    def test_two_messages_in_one_datagram(self):
        body = attr(ev.ATTR_CDEV_ID, struct.pack("<I", 2)) + attr(ev.ATTR_CDEV_STATE, struct.pack("<I", 7))
        found = list(ev.messages(message(12, body) + message(5, attr(1, b"abc"))))
        self.assertEqual([c for c, _ in found], [12, 5])
        self.assertEqual(struct.unpack("<I", found[0][1][ev.ATTR_CDEV_STATE])[0], 7)
        self.assertEqual(found[1][1], {1: b"abc"})

    def test_errors_and_cut_data_give_nothing(self):
        self.assertEqual(list(ev.messages(message(3, b"", kind=2))), [])
        self.assertEqual(list(ev.messages(b"\1\0\0")), [])
        self.assertEqual(list(ev.messages(struct.pack("<IH", 4, 20) + bytes(30))), [])
        self.assertEqual(ev.attributes(b"\0\0\0\0rest"), {})


class Throttling(unittest.TestCase):
    def setUp(self):
        self.now, self.logged = 100.0, []
        self.throttle = ev.Throttle(
            log=lambda text, priority, **fields: self.logged.append((text, priority, fields)),
            snapshot=lambda: {"macsmc_soc_die/temp1": 101500, "policy0/MHz": 3000, "policy12/MHz": 4100},
            clock=lambda: self.now)

    def test_first_step_has_all_sensors(self):
        self.throttle.step(1, 3, "cpufreq-cpu6", "15")
        text, priority, fields = self.logged[0]
        self.assertEqual(text, "throttling: cpufreq-cpu6 at step 3 of 15, chip 102 C, policy0 3000 MHz, policy12 4100 MHz")
        self.assertEqual(priority, 4)
        self.assertEqual(json.loads(fields["SENSORS"])["macsmc_soc_die/temp1"], 101500)

    def test_fast_steps_are_counted_not_logged(self):
        for level in range(1, 9):
            self.throttle.step(1, level, "cpu", "15")
            self.now += 0.5
        self.assertEqual(len(self.logged), 1)
        self.now += 10
        self.throttle.step(1, 9, "cpu", "15")
        self.assertEqual(len(self.logged), 2)

    def test_the_end_comes_when_the_last_cluster_is_free(self):
        self.throttle.step(1, 1, "a", "15")
        self.throttle.step(2, 1, "b", "20")
        self.now += 42
        self.throttle.step(1, 0, "a", "15")
        self.assertFalse([t for t, _, _ in self.logged if "ended" in t])
        self.throttle.step(2, 0, "b", "20")
        self.assertEqual(self.logged[-1][0], "throttling ended after 42 s and 4 steps")

    def test_a_repeated_state_is_no_step(self):
        self.throttle.step(1, 0, "a", "15")
        self.assertEqual(self.logged, [])


class FileChanges(unittest.TestCase):
    def report(self, names):
        logged = []
        with tempfile.TemporaryDirectory() as folder:
            store = os.path.join(folder, "files")
            ev.report_file("written", "/boot/x", 42, names, log=lambda *a, **k: logged.append(a), store=store)
            return logged[0], ev.read(store)

    def test_a_stranger_is_remembered(self):
        (text, priority), stored = self.report(["cp", "bash", "sshd"])
        self.assertEqual(text, "/boot/x was written by cp (42), started by bash")
        self.assertEqual(priority, 4)
        self.assertIn(text, stored)

    def test_an_update_is_only_logged(self):
        (_, priority), stored = self.report(["cp", "sh", "rpm", "dnf5"])
        self.assertEqual((priority, stored), (6, None))

    def test_long_names_are_known_in_the_kernels_short_form(self):
        self.assertEqual(self.report(["grub2-set-bootf", "systemd"])[0][1], 6)

    def test_a_process_that_is_gone_counts_as_a_stranger(self):
        (text, priority), _ = self.report([])
        self.assertIn("a process that has ended (42)", text)
        self.assertEqual(priority, 4)

    def test_names_of_a_finished_process_come_from_the_kernel_program(self):
        class Fake:
            def names(self, pid):
                return ["cp", "bash"] if pid == 2 ** 22 + 1 else []
        self.assertEqual(ev.lineage(2 ** 22 + 1, Fake()), ["cp", "bash"])

    def test_without_the_kernel_program_there_are_no_names(self):
        self.assertEqual(ev.Exited("/sys/fs/bpf/does-not-exist").names(1), [])

    def test_the_ring_buffer_keeps_the_newest_programs(self):
        def ended(pid, *names):
            data = ctypes.create_string_buffer(struct.pack("<I", pid) + b"".join(n.ljust(16, b"\0") for n in names) + bytes(16 * (8 - len(names))), 132)
            exited.record(None, ctypes.addressof(data), 132)
        exited = ev.Exited("/sys/fs/bpf/does-not-exist")
        for pid in range(1, ev.Exited.KEEP + 1):
            ended(pid, b"cp", b"bash")
        ended(1, b"mv")                 # the number is used again
        ended(9999, b"rm", b"sh")
        self.assertEqual(exited.names(1), ["mv"])
        self.assertEqual(exited.names(2), [])
        self.assertEqual(exited.names(3), ["cp", "bash"])
        self.assertEqual(exited.names(9999), ["rm", "sh"])

    def test_lineage_ends_at_the_first_process(self):
        names = ev.lineage(os.getpid())
        self.assertIn(names[-1], ("systemd", "init"))
        self.assertEqual(ev.lineage(0), [])


if __name__ == "__main__":
    unittest.main()
