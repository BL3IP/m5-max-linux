#!/usr/bin/python3
"""m5-bisect-ci: build a kernel or Mesa, try it on the Mac, and find the commit that broke something.

Runs on a build host that reaches the Mac over SSH.

  m5-bisect-ci.py --mac user@mac once   kernel REF       --check CMD
  m5-bisect-ci.py --mac user@mac bisect kernel GOOD BAD  --check CMD
  m5-bisect-ci.py --mac user@mac bisect mesa   GOOD BAD  --check CMD
  m5-bisect-ci.py nightly BRANCHES.txt [--mac ...] [--archive FOLDER] [--check CMD]
        which of our branches still merge and build; keeps the Mac's test results; with --check it
        also starts all branches together on the Mac and names the one that breaks CMD

CMD runs on the Mac: exit 0 = good, 125 = cannot say, anything else = bad. For Mesa it runs with
VK_DRIVER_FILES set to the new build, so nothing is installed and nothing restarts.

A kernel is started once (scripts/m5dev_kernel.sh): whatever happens, the next start is the
installed kernel again. If the Mac doesn't come back with the new kernel, the commit is bad. The
runner waits PAUSE seconds between two restarts, and at the end it goes back to the installed
kernel and removes its own.

A test that fails by chance would send a bisection to the wrong commit. So the Mac gets a minute of
rest after a start, a commit counts as bad only if CMD fails TRIES times, and the commit before the
culprit has to be good.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
SKIP = 125
MESA = "/var/tmp/m5-mesa"
MESA_IMAGE = "ghcr.io/aurora-silicon/mesa-ci:fedora44"
MESA_OPTIONS = "-Dgallium-drivers=aurora -Dvulkan-drivers=aurora -Dplatforms=wayland,x11 -Dbuildtype=release"


def log(text: str) -> None:
    print(f"== {time.strftime('%T')} {text}", flush=True)


def run(cmd: list[str], cwd: str | None = None, env: dict | None = None, timeout: int = 7200) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, cwd=cwd, env={**os.environ, **(env or {})}, stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, timeout=timeout, check=False)


def judge(attempt, tries: int, rest: float) -> int:
    """Runs a check until it says something else than "bad", at most tries times."""
    for left in range(tries - 1, -1, -1):
        code = attempt()
        if code in (0, SKIP) or not left:
            return code
        log(f"failed, trying again ({left} left)")
        time.sleep(rest)
    raise ValueError("tries must be at least 1")


def git(repo: str, *args: str) -> str:
    done = run(["git", "-C", repo, *args])
    if done.returncode:
        raise SystemExit(f"git {' '.join(args)}: {done.stderr.strip()}")
    return done.stdout.strip()


class Mac:
    def __init__(self, address: str):
        self.address = address

    def ssh(self, command: str, timeout: int = 3600) -> subprocess.CompletedProcess:
        return run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", self.address, command], timeout=timeout)

    def kernel(self) -> str | None:
        done = self.ssh("uname -r", 30)
        return done.stdout.strip() if done.returncode == 0 else None

    def in_use(self) -> bool:
        """Is somebody logged in at the screen? Then no restart."""
        return bool(re.search(r"seat0.* user ", self.ssh("loginctl list-sessions --no-legend").stdout))


def run_check(mac: Mac, command: str) -> int:
    done = mac.ssh(command)
    log(f"check: exit {done.returncode} {done.stdout.strip()[-150:]!r}")
    return done.returncode


class Kernel:
    """Builds with m5dev_kernel.sh and starts the result once."""

    REST = 60       # seconds for a Mac that has just started, and between two tries

    def __init__(self, mac: Mac, repo: str, pause: int, tries: int):
        self.mac, self.repo, self.pause, self.tries = mac, repo, pause, tries
        self.installed = mac.kernel()
        if not self.installed or "-m5dev-" in self.installed:
            raise SystemExit(f"the Mac has to run its installed kernel at the start, not {self.installed}")
        self.tried: list[str] = []
        self.last_start = 0.0

    def script(self, *args: str, timeout: int = 7200) -> subprocess.CompletedProcess:
        return run([f"{HERE}/m5dev_kernel.sh", *args], env={"M5": self.mac.address, "SRC": self.repo, "FETCH": "no"}, timeout=timeout)

    def try_commit(self, commit: str, check: str) -> int:
        done = self.script("build", commit)
        release = re.search(r"BUILD_OK (\S+)", done.stdout)
        if done.returncode or not release:
            log(f"does not build: {(done.stdout + done.stderr).strip().splitlines()[-1:]}")
            return SKIP
        if self.mac.in_use():
            raise SystemExit("somebody is logged in at the Mac: stopping before a restart")
        if self.script("deploy").returncode:
            raise SystemExit("could not copy the kernel to the Mac")
        self.tried.append(release[1])
        self.wait_for_pause()
        self.script("boot")
        self.last_start = time.time()
        now = self.mac.kernel()
        if now != release[1]:
            log(f"it did not start; the Mac runs {now}")
            self.wait_for_installed()
            return 1
        self.mac.ssh("systemctl is-system-running --wait")
        time.sleep(self.REST)
        return judge(lambda: run_check(self.mac, check), self.tries, self.REST)

    def wait_for_pause(self) -> None:
        left = self.last_start + self.pause - time.time()
        if left > 0:
            log(f"waiting {left:.0f} s before the next restart")
            time.sleep(left)

    def wait_for_installed(self) -> None:
        for _ in range(60):
            if self.mac.kernel() == self.installed:
                return
            time.sleep(15)
        raise SystemExit("the Mac does not answer. Hold its power button, then start it: it takes the installed kernel.")

    def finish(self) -> None:
        if self.mac.kernel() != self.installed:
            self.wait_for_pause()
            self.mac.ssh("sudo systemctl reboot")
            time.sleep(20)
            self.wait_for_installed()
        for release in self.tried:
            log(self.script("remove", release).stdout.strip())
        log(f"the Mac runs {self.mac.kernel()}")


class Mesa:
    """Builds on the Mac in a container, into a folder of its own."""

    def __init__(self, mac: Mac, repo: str, _pause: int, tries: int):
        self.mac, self.repo, self.tries = mac, repo, tries
        self.mac.ssh(f"mkdir -p {MESA}/src {MESA}/ccache")

    def try_commit(self, commit: str, check: str) -> int:
        archive = subprocess.Popen(["git", "-C", self.repo, "archive", commit], stdout=subprocess.PIPE)
        # rsync keeps the time of unchanged files, so only changed ones are compiled again
        unpack = f"rm -rf {MESA}/new && mkdir {MESA}/new && tar -x -C {MESA}/new && rsync -rlc --delete {MESA}/new/ {MESA}/src/"
        subprocess.run(["ssh", "-o", "BatchMode=yes", self.mac.address, unpack], stdin=archive.stdout, check=True)
        inside = ("cd /w/src && export CC='ccache clang' CXX='ccache clang++' CCACHE_DIR=/w/ccache && "
                  f"{{ [ -d /w/build ] || meson setup /w/build {MESA_OPTIONS}; }} && meson compile -C /w/build && "
                  "rm -rf /w/root && DESTDIR=/w/root meson install -C /w/build")
        done = self.mac.ssh(f"podman run --rm -v {MESA}:/w:Z {MESA_IMAGE} bash -c {shell_quote(inside)} >{MESA}/build.log 2>&1")
        if done.returncode:
            log("does not build: " + self.mac.ssh(f"grep -m1 -E 'error|ERROR|FAILED' {MESA}/build.log").stdout.strip()[:200])
            return SKIP
        icd = self.mac.ssh(f"find {MESA}/root -name 'aurora_icd*.json'").stdout.strip()
        if not icd:
            raise SystemExit("the build has no Vulkan driver")
        # the file names the library's place after a real installation
        self.mac.ssh(f"""sed -i 's|"library_path": *"/*|"library_path": "{MESA}/root/|' {icd}""")
        command = f"export VK_DRIVER_FILES={icd} MESA_SHADER_CACHE_DISABLE=true; {check}"
        return judge(lambda: run_check(self.mac, command), self.tries, 1)

    def finish(self) -> None:
        self.mac.ssh(f"rm -rf {MESA}/root {MESA}/new")


def shell_quote(text: str) -> str:
    return "'" + text.replace("'", "'\"'\"'") + "'"


def bisect(repo: str, good: str, bad: str, attempt, *options: str) -> str:
    """git bisect with our own test. Returns git's last words, or why they can't be trusted."""
    start, known = git(repo, "rev-parse", "HEAD"), {}

    def test(commit: str) -> int:
        log(f"trying {git(repo, 'log', '-1', '--format=%h %s', commit)}")
        known[commit] = attempt(commit)
        log({0: "good", SKIP: "skip"}.get(known[commit], "bad"))
        return known[commit]

    out = git(repo, "bisect", "start", *options, bad, good)
    log(out.splitlines()[0])
    try:
        # newer versions of git write 'bad' in quotes
        while not (found := re.search(r"([0-9a-f]{40}) is the first '?bad'? commit", out)) and "only 'skip'ped commits" not in out:
            commit = git(repo, "rev-parse", "HEAD")
            word = {0: "good", SKIP: "skip"}.get(test(commit), "bad")
            done = run(["git", "-C", repo, "bisect", word, commit])     # "only skipped left" is exit code 2
            out = done.stdout + done.stderr
        if found:
            before = git(repo, "rev-parse", f"{found[1]}^")
            if known.get(before) is None and test(before) not in (0, SKIP):
                return f"{before} fails too, although it was called good: the trouble is older, or the check is not reliable"
        return out.strip()
    finally:
        run(["git", "-C", repo, "bisect", "reset", start])


MERGE = ["-c", "user.name=nightly", "-c", "user.email=nightly@localhost", "merge", "-q", "--no-ff", "--no-edit"]


def merge(tree: str, branch: str) -> list[str]:
    """Merges a branch into the worktree. The files in conflict; the worktree stays as it was then."""
    if run(["git", "-C", tree, *MERGE, branch]).returncode == 0:
        return []
    files = run(["git", "-C", tree, "diff", "--name-only", "--diff-filter=U"]).stdout.split()
    run(["git", "-C", tree, "merge", "--abort"])
    return files or ["(cannot merge)"]


def nightly(path: str, base: str, mac: Mac | None, check: str | None, archive: str | None, pause: int, tries: int) -> int:
    """Each line of the file: REPOSITORY BRANCH BUILD-COMMAND, the command runs in the merged tree.

    With --check, all branches that merge and build are put together, started once on the Mac and
    tested. If that fails, a bisection over the merges names the branch.
    """
    bad, usable = 0, {}
    print(f"# {time.strftime('%F %T')}", flush=True)
    with open(path, encoding="utf-8") as f:
        lines = [line.split(None, 2) for line in f if line.strip() and not line.startswith("#")]
    for repo in {os.path.expanduser(line[0]) for line in lines}:
        git(repo, "fetch", "-q", "--all")
    for repo, branch, build in lines:
        repo = os.path.expanduser(repo)
        tree = os.path.expanduser(f"~/.cache/m5-nightly/{os.path.basename(repo)}")
        if not os.path.isdir(tree):
            git(repo, "worktree", "add", "-q", "--detach", tree, base)
        git(tree, "checkout", "-q", "--force", "--detach", base)
        if run(["git", "-C", tree, "merge-base", "--is-ancestor", branch, "HEAD"]).returncode == 0:
            print(f"merged    {branch}")
            continue
        conflict = merge(tree, branch)
        if conflict:
            print(f"CONFLICT  {branch}: {' '.join(conflict)}")
            bad += 1
            continue
        done = run(["bash", "-c", build], cwd=tree)
        if done.returncode:
            print(f"NO BUILD  {branch}: {(done.stdout + done.stderr).strip().splitlines()[-1:]}")
            bad += 1
            continue
        print(f"ok        {branch}")
        usable.setdefault(tree, []).append(branch)
    if archive and mac:
        folder = os.path.join(os.path.expanduser(archive), time.strftime("%Y%m%d-%H%M%S"))
        os.makedirs(folder)
        done = run(["rsync", "-a", "-e", "ssh -o BatchMode=yes", f"{mac.address}:/var/lib/m5-gate/", f"{mac.address}:/var/lib/m5-sentinel/state.json", folder])
        print(f"archived  {len(os.listdir(folder))} files in {folder}" if done.returncode == 0 else f"NO ARCHIVE: {done.stderr.strip()[-200:]}")
        bad += done.returncode != 0
    if check and mac:
        for tree, branches in usable.items():
            bad += together(tree, branches, base, mac, check, pause, tries)
    return 1 if bad else 0


def together(tree: str, branches: list[str], base: str, mac: Mac, check: str, pause: int, tries: int) -> int:
    git(tree, "checkout", "-q", "--force", "--detach", base)
    first = git(tree, "rev-parse", "HEAD")
    for branch in branches:
        conflict = merge(tree, branch)
        if conflict:
            print(f"left out  {branch}: conflicts with another branch of ours in {' '.join(conflict)}")
    last = git(tree, "rev-parse", "HEAD")
    target = Kernel(mac, tree, pause, tries)
    try:
        code = target.try_commit(last, check)
        print(f"together  {'good' if code == 0 else 'cannot say' if code == SKIP else 'BAD'}")
        if code in (0, SKIP):
            return code != 0
        print(bisect(tree, first, last, lambda commit: target.try_commit(commit, check), "--first-parent"))
        return 1
    finally:
        target.finish()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--mac", help="user@host of the Mac")
    parser.add_argument("--repo", help="git tree of the kernel or Mesa on this host")
    parser.add_argument("--pause", type=int, default=600, help="seconds between two restarts (600)")
    parser.add_argument("--tries", type=int, default=3, help="how often CMD has to fail before a commit is bad (3)")
    parser.add_argument("--check", help="command on the Mac")
    parser.add_argument("--base", default="origin/main")
    parser.add_argument("--archive", metavar="FOLDER")
    parser.add_argument("words", nargs="+", metavar="once|bisect|nightly ...")
    args = parser.parse_args()
    if args.tries < 1:
        parser.error("--tries must be at least 1")
    action, *rest = args.words
    if action == "nightly" and len(rest) == 1:
        return nightly(rest[0], args.base, Mac(args.mac) if args.mac else None, args.check, args.archive, args.pause, args.tries)
    if action not in ("once", "bisect") or len(rest) != (2 if action == "once" else 3) or rest[0] not in ("kernel", "mesa"):
        parser.error("see --help")
    if not (args.mac and args.repo and args.check):
        parser.error("--mac, --repo and --check are needed")
    kind, repo = rest[0], os.path.expanduser(args.repo)
    target = (Kernel if kind == "kernel" else Mesa)(Mac(args.mac), repo, args.pause, args.tries)
    try:
        if action == "once":
            code = target.try_commit(git(repo, "rev-parse", rest[1]), args.check)
            log("good" if code == 0 else "cannot say" if code == SKIP else "bad")
            return code
        print(bisect(repo, rest[1], rest[2], lambda commit: target.try_commit(commit, args.check)))
        return 0
    finally:
        target.finish()


if __name__ == "__main__":
    sys.exit(main())
