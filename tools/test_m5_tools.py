"""Tests for the judging parts of m5-parity-bench, m5-delta-report and m5-certify-all: python3 -m unittest test_m5_tools"""
import importlib.util
import json
import os
import tempfile
import unittest
from unittest import mock


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(os.path.dirname(os.path.abspath(__file__)), f"{name}.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


parity, delta, certify, audit = map(load, ("m5-parity-bench", "m5-delta-report", "m5-certify-all", "m5-silicon-audit"))


class Parity(unittest.TestCase):
    more = parity.Test("speed", "GB/s", True, 0.05, None)
    less = parity.Test("wait", "us", False, 0.05, None)

    def test_margins_work_in_both_directions(self):
        v = lambda test, now, before: parity.verdict(test, {"value": now}, {"value": before})
        self.assertEqual([v(self.more, 94, 100), v(self.more, 96, 100), v(self.more, 106, 100)], ["worse", "ok", "better"])
        self.assertEqual([v(self.less, 106, 100), v(self.less, 104, 100), v(self.less, 94, 100)], ["worse", "ok", "better"])

    def test_a_test_that_stopped_working_is_worse(self):
        self.assertEqual(parity.verdict(self.more, {"missing": "x"}, {"value": 1}), "worse")
        self.assertEqual(parity.verdict(self.more, {"missing": "x"}, None), "missing")
        self.assertEqual(parity.verdict(self.more, {"value": 1}, {"missing": "x"}), "new")

    def test_the_count_of_worse_results(self):
        lines, bad = parity.compare((self.more, self.less), {"speed": {"value": 50}, "wait": {"value": 1}},
                                    {"speed": {"value": 100}, "wait": {"value": 1}}, {"wait": {"value": 2}})
        self.assertEqual(bad, 1)
        self.assertIn("200% of macOS", lines[2])


class Delta(unittest.TestCase):
    def test_less_power_is_better(self):
        table = list(delta.rows({"results": {"p": {"value": 5, "unit": "W"}, "g": {"value": 99, "unit": "fps"}, "x": {"missing": "?"}}},
                                {"results": {"p": {"value": 10, "unit": "W"}, "g": {"value": 100, "unit": "fps"}, "m": {"value": 1, "unit": "s"}}}))
        self.assertEqual([(r[0], r[5]) for r in table], [("p", "Linux ahead"), ("g", "equal"), ("m", "only one side")])
        self.assertIn("ahead in 1, equal in 1, behind in 0. 1 exist", delta.summary(table))


class Certificate(unittest.TestCase):
    def result(self, data):
        with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
            json.dump(data, f)
            f.flush()
            return certify.result_file(f.name, "the gate", lambda d: (d["exit"] == 0, d["verdict"]))

    def test_a_result_of_another_kernel_does_not_count(self):
        self.assertEqual(self.result({"kernel": "other", "exit": 0, "verdict": "open"}).state, certify.SKIP)
        here = os.uname().release
        self.assertEqual(self.result({"kernel": here, "exit": 0, "verdict": "open"}).state, certify.OK)
        self.assertEqual(self.result({"kernel": here, "exit": 1, "verdict": "closed"}).state, certify.BAD)

    def test_a_missing_result_is_not_fine(self):
        self.assertEqual(certify.result_file("/nonexistent", "the gate", None).state, certify.SKIP)

    def test_only_real_faults_are_counted(self):
        def state(text):
            with mock.patch.object(certify, "run", return_value=(0, text)):
                return certify.kernel_log().state
        self.assertEqual(state("iommu: Default domain type: Translated"), certify.OK)
        self.assertEqual(state("apple-dart 5000.iommu: translation fault: status 0x1"), certify.BAD)
        self.assertEqual(state("drm_aurora 2302600000.gpu: GPU timed out"), certify.BAD)


class Idle(unittest.TestCase):
    summary = "domain status children\n /device runtime\n-----\nsio   on    0\n    5000.dma   active  0 SW\natc1  off-0   0\n"

    def test_power_domains_without_their_devices(self):
        self.assertEqual(audit.domains(self.summary), {"sio": True, "atc1": False})

    def test_interrupts_are_added_over_all_cpus(self):
        text = "     CPU0 CPU1\n 12:  5  7  AIC 1  nvme\nIPI0:  1  2  Rescheduling interrupts\nErr: 0\n"
        self.assertEqual(audit.interrupts(text), {"12: AIC 1 nvme": 12, "IPI0: Rescheduling interrupts": 3, "Err: Err:": 0})

    def test_a_domain_that_stays_on_is_named(self):
        old = {"power domains": {"sio": True, "atc1": False}, "asleep %": {"CPU 0-5": 99}, "numbers": {"GPU busy %": 0, "interrupts /s": 100}}
        new = {"power domains": {"sio": True, "atc1": True, "new": True}, "asleep %": {"CPU 0-5": 90}, "numbers": {"GPU busy %": 1, "interrupts /s": 900}}
        self.assertEqual(audit.worse(new, old), ["power domain atc1 is on, was off", "CPU 0-5 sleeps 90% of the time, was 99%", "interrupts /s: 900, was 100"])
        self.assertEqual(audit.worse(old, old), [])


if __name__ == "__main__":
    unittest.main()
