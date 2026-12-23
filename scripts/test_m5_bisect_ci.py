"""Tests for m5-bisect-ci with a small git repository and no Mac: python3 -m unittest test_m5_bisect_ci"""
import contextlib
import importlib.util
import io
import os
import subprocess
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("ci", os.path.join(os.path.dirname(os.path.abspath(__file__)), "m5-bisect-ci.py"))
ci = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ci)


class Bisect(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.repo = folder.name
        quiet = contextlib.redirect_stdout(io.StringIO())
        quiet.__enter__()
        self.addCleanup(quiet.__exit__, None, None, None)
        self.git("init", "-q", "-b", "main")
        self.commits = [self.commit(n) for n in range(10)]

    def git(self, *args):
        return subprocess.run(["git", "-C", self.repo, "-c", "user.name=t", "-c", "user.email=t@localhost", *args],
                              check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, number):
        with open(os.path.join(self.repo, "file"), "w", encoding="ascii") as f:
            f.write(str(number))
        self.git("add", "file")
        self.git("commit", "-q", "-m", f"commit {number}")
        return self.git("rev-parse", "HEAD")

    def find(self, answer):
        """Bisects commits 0 (good) to 9 (bad); answer gives the exit code for a commit's number."""
        return ci.bisect(self.repo, self.commits[0], self.commits[9], lambda c: answer(self.commits.index(c)))

    def test_the_first_bad_commit_is_found(self):
        for culprit in (1, 4, 9):
            self.assertIn(self.commits[culprit], self.find(lambda n: int(n >= culprit)).splitlines()[0])
        self.assertEqual(self.git("rev-parse", "HEAD"), self.commits[9])

    def test_commits_that_do_not_build_are_skipped(self):
        self.assertIn(self.commits[7], self.find(lambda n: ci.SKIP if n in (3, 4, 5) else int(n >= 7)).splitlines()[0])

    def test_a_check_that_always_fails_blames_nobody(self):
        words = self.find(lambda n: 1)
        self.assertIn("fails too, although it was called good", words)
        self.assertNotIn("is the first", words)


class Judge(unittest.TestCase):
    def judge(self, *codes, tries=3):
        answers = iter(codes)
        with contextlib.redirect_stdout(io.StringIO()):
            return ci.judge(lambda: next(answers), tries, 0)

    def test_one_failure_by_chance_does_not_count(self):
        self.assertEqual(self.judge(1, 0), 0)
        self.assertEqual(self.judge(1, 1, 0), 0)

    def test_failing_every_time_is_bad(self):
        self.assertEqual(self.judge(1, 1, 7), 7)
        self.assertEqual(self.judge(1, tries=1), 1)

    def test_cannot_say_ends_the_tries(self):
        self.assertEqual(self.judge(ci.SKIP), ci.SKIP)


class Merges(Bisect):
    def test_a_conflict_is_named_and_leaves_the_tree_clean(self):
        self.git("checkout", "-q", "-b", "ours", self.commits[5])
        self.commit("ours")
        self.git("checkout", "-q", "main")
        self.assertEqual(ci.merge(self.repo, "ours"), ["file"])
        self.assertEqual(self.git("status", "--porcelain"), "")


if __name__ == "__main__":
    unittest.main()
