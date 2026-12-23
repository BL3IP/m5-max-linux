"""Tests for m5-flame: python3 -m unittest test_m5_flame"""
import importlib.util
import os
import unittest

spec = importlib.util.spec_from_file_location("m5_flame", os.path.join(os.path.dirname(__file__), "m5-flame.py"))
fl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fl)

SCRIPT = """\
stress-ng [013]
\t    ffff80008 inner+0x1c ([kernel.kallsyms])
\t    ffff80010 middle ([kernel.kallsyms])
\t          4000 main+0x4 (/usr/bin/stress-ng)

Web Content;x [002]
\t          5000 std::vector<int, std::allocator<int> >::at(unsigned long)+0x4 (/usr/lib/a (deleted))

stress-ng [013]
\t    ffff80008 inner+0x20 ([kernel.kallsyms])
\t    ffff80010 middle ([kernel.kallsyms])
\t          4000 main+0x4 (/usr/bin/stress-ng)

swapper [000]
"""


class Flame(unittest.TestCase):
    def test_equal_stacks_are_added_and_clusters_kept_apart(self):
        found = fl.fold(SCRIPT.splitlines())
        self.assertEqual(found["p"], {"stress-ng;main;middle;inner": 2})
        self.assertEqual(found["m"], {
            "Web_Content:x;std::vector<int, std::allocator<int> >::at(unsigned long)": 1, "swapper": 1})

    def test_slowest_percent(self):
        self.assertEqual(fl.slowest([1] * 495 + [9] * 5), 9)
        self.assertEqual(fl.slowest([1] * 499 + [9]), 1)
        self.assertEqual(fl.slowest([3]), 3)


if __name__ == "__main__":
    unittest.main()
