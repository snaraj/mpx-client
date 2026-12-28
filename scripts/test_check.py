"""Exercise the gate's merge rule and lanes with synthetic repositories and commands."""
from contextlib import chdir, redirect_stdout
import io
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from scripts import check


class Receipts(unittest.TestCase):
    """Only a landed merge that kept its branch's exact tree may skip the gate."""

    def setUp(self):
        root = self.enterContext(TemporaryDirectory())
        self.enterContext(chdir(root))
        self.log = self.enterContext(redirect_stdout(io.StringIO()))
        # A hook or rebase exports GIT_DIR. These commits must never reach that repository.
        self.environment = {key: value for key, value in os.environ.items() if not key.startswith(("GIT_", "MPX_"))} | {
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}
        self.enterContext(patch.dict(os.environ, self.environment, clear=True))
        self.tools, original = "tool 1", check.output

        def output(*cmd):
            if cmd[0] == "git":
                return original(*cmd)
            if self.tools is None:
                raise FileNotFoundError(cmd[0])
            return self.tools

        self.enterContext(patch.object(check, "output", output))
        for stage in ("contract", "profiles", "lanes", "package"):
            self.enterContext(patch.object(check, stage))
        self.source = self.enterContext(patch.object(check, "source"))
        self.git("init", "-qb", "main")
        self.commit("base")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("switch", "-qc", "topic")
        self.commit("topic")

    def git(self, *args):
        subprocess.run(["git", *args], check=True, stdout=subprocess.DEVNULL)

    def commit(self, name):
        Path(name).write_text(name)
        self.git("add", name)
        self.git("commit", "-qm", name)

    def merge(self, *, landed=True):
        self.git("switch", "-q", "main")
        self.git("merge", "-q", "--no-ff", "-m", "merge", "topic")
        if landed:
            self.git("update-ref", "refs/remotes/origin/main", "HEAD")

    def ran(self):
        self.source.reset_mock()
        check.verify()
        return self.source.called

    def test_identical_landed_merge_is_the_only_reuse(self):
        self.assertTrue(self.ran())
        self.assertTrue(self.ran(), "the same branch commit always runs again")
        self.merge(landed=False)
        self.assertTrue(self.ran(), "a test merge of an open pull request")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.assertFalse(self.ran())
        self.assertIn("same source tree", self.log.getvalue())
        with patch.dict(os.environ, MPX_FRESH="1"):
            self.assertTrue(self.ran())

    def test_any_difference_runs_the_gate(self):
        self.assertTrue(self.ran())
        self.merge()
        self.tools = "tool 2"
        self.assertTrue(self.ran())
        self.tools = "tool 1"
        with patch.dict(os.environ, RUSTFLAGS="-C debuginfo=0"):
            self.assertTrue(self.ran())
        self.commit("after the merge")
        self.assertTrue(self.ran())
        Path("base").write_text("edited")
        with self.assertRaisesRegex(SystemExit, "pending changes"):
            check.verify()

    def test_a_changed_or_missing_tool_keeps_no_result(self):
        def upgrade(): self.tools = "tool 2"
        self.source.side_effect = upgrade
        self.assertTrue(self.ran())
        self.source.side_effect = self.tools = None
        self.assertTrue(self.ran())
        self.assertFalse(Path(".git/mpx-gates").exists())

    def test_a_replaced_commit_is_not_the_tested_one(self):
        self.assertTrue(self.ran())
        self.git("switch", "-qc", "other", "main")
        self.commit("untested")
        self.git("switch", "-q", "main")
        self.git("replace", "topic", "other")
        self.merge()
        self.assertTrue(Path("untested").exists())
        self.assertTrue(self.ran())

    def test_failed_run_or_moved_base_runs_the_gate(self):
        self.source.side_effect = SystemExit("FAIL")
        with self.assertRaises(SystemExit):
            self.ran()
        self.source.side_effect = None
        self.merge()
        self.assertTrue(self.ran())
        self.git("switch", "-q", "topic")
        self.commit("second")
        self.assertTrue(self.ran())
        self.git("switch", "-q", "main")
        self.commit("another change landed first")
        self.merge()
        self.assertTrue(self.ran())


class Lanes(unittest.TestCase):
    def setUp(self):
        self.idle = self.enterContext(patch.object(check, "idle_cores", return_value=8))
        self.enterContext(chdir(self.enterContext(TemporaryDirectory())))

    def test_a_process_that_outlives_its_step_does_not_hold_the_gate(self):
        code = ("import subprocess,sys;subprocess.Popen([sys.executable,'-c','import time;time.sleep(20)']);"
                "print('timed out');sys.exit(1)")
        original, started = subprocess.run, check.time.monotonic()
        with (patch.object(check, "cargo"), redirect_stdout(io.StringIO()) as log, self.assertRaises(SystemExit),
              patch.object(check.subprocess, "run", lambda args, **options: original([sys.executable, "-c", code], **options))):
            check.lanes()
        self.assertLess(check.time.monotonic() - started, 10)
        self.assertIn("timed out", log.getvalue())

    def test_a_busy_mac_runs_one_lane_at_a_time(self):
        code = "import os,time\nos.mkdir('busy')\ntime.sleep(.3)\nos.rmdir('busy')"
        original, wait = subprocess.run, check.time.sleep
        with (patch.object(check, "cargo"), redirect_stdout(io.StringIO()) as log,
              patch.object(check.time, "sleep", lambda seconds: wait(min(seconds, .05))),
              patch.object(check.subprocess, "run", lambda args, **options: original([sys.executable, "-c", code], **options))):
            self.idle.return_value = 0.5
            check.lanes()
            self.assertEqual(log.getvalue().count(": passed in"), len(check.LANES))
            # The same lanes do overlap, and so collide, when processors are idle
            # or when a lane has waited long enough.
            for idle, clock in ((8, check.time.monotonic), (0.5, iter(range(0, 10**6, 11)).__next__)):
                self.idle.return_value = idle
                with patch.object(check.time, "monotonic", clock), self.assertRaises(SystemExit):
                    check.lanes()

    def test_failure_shows_output_and_fails_the_gate(self):
        original = subprocess.run
        for bad in (*check.LANES, None):
            def run(args, **options):
                code = f"import sys;print('from',{args[-1]!r});sys.exit({int(args[-1] == bad)})"
                return original([sys.executable, "-c", code], **options)
            with (patch.object(check, "cargo"), patch.object(check.subprocess, "run", run), redirect_stdout(io.StringIO()) as log):
                if bad:
                    with self.assertRaisesRegex(SystemExit, bad):
                        check.lanes()
                    self.assertIn(f"== {bad}: FAILED", log.getvalue())
                    self.assertIn(f"from {bad}\n", log.getvalue())
                    self.assertNotIn("PASS mpx/arm64", log.getvalue())
                else:
                    check.lanes()
                    self.assertEqual(log.getvalue().count(": passed in"), len(check.LANES))
                    self.assertIn("PASS mpx/arm64", log.getvalue())


if __name__ == "__main__":
    unittest.main()
