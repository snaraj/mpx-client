"""Exercise the gate's merge rule and lanes with synthetic repositories and commands."""
from contextlib import chdir, redirect_stdout
import io
import os
from pathlib import Path
import re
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
        # Nothing here may depend on this Mac's Xcode, Cargo or Clippy settings.
        self.home = Path(self.enterContext(TemporaryDirectory())).resolve()
        self.environment["HOME"] = str(self.home)
        for key in [key for key in self.environment if key.startswith(check.SETTINGS) or key in check.PASSED_ON[-3:]]:
            del self.environment[key]
        self.enterContext(patch.dict(os.environ, self.environment, clear=True))
        self.enterContext(patch.object(check, "XCODE", self.home))
        self.enterContext(patch.object(check, "gettempdir", return_value=str(self.home / "tmp")))
        self.enterContext(patch.object(check, "which", return_value="/fixture/tool"))
        self.tools = "tool 1"

        def output(*cmd):
            if cmd[0] == "git":  # Apple's git refuses to start with the settings some tests choose.
                return subprocess.check_output(cmd, text=True, env=self.environment).strip()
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
        subprocess.run(["git", *args], check=True, stdout=subprocess.DEVNULL, env=self.environment)

    def commit(self, name):
        Path(name).write_text(name)
        self.git("add", name)
        self.git("commit", "-qm", name)

    def merge(self, *, landed=True):
        self.git("switch", "-q", "main")
        self.git("merge", "-q", "--no-ff", "-m", "merge", "topic")
        if landed:
            self.git("update-ref", "refs/remotes/origin/main", "HEAD")

    def ran(self, gate=check.quick):
        self.source.reset_mock()
        check.recorded(gate, whole=True)
        return self.source.called

    def fails(self, whole=True):
        self.source.side_effect = SystemExit("FAIL")
        with self.assertRaises(SystemExit):
            check.recorded(check.quick, whole=whole)
        self.source.side_effect = None

    def next_topic(self, name):
        self.git("switch", "-q", "topic")
        self.commit(name)

    def test_identical_landed_merge_is_the_only_reuse(self):
        self.assertTrue(self.ran(check.verify))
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
            check.recorded(check.verify, whole=True)

    def test_a_newer_failure_cancels_the_pass(self):
        for whole in (True, False):  # The whole gate, or only its source checks.
            self.assertTrue(self.ran())
            self.fails(whole)
            self.merge()
            self.assertTrue(self.ran(), "failed on the branch after it passed")
            self.assertFalse(self.ran(), "the merge itself passed since")
            with patch.dict(os.environ, MPX_FRESH="1"):
                self.fails()
            self.assertTrue(self.ran(), "failed on the merge after the branch passed")
            self.next_topic(f"next {whole}")

    def test_a_failure_with_other_tools_or_settings_counts(self):
        for number, tools in enumerate(("tool 2", None, "tool 1")):
            self.assertTrue(self.ran())
            self.tools = tools
            with patch.dict(os.environ, MPX_CHECK_JOBS="1"):
                self.fails()
            self.tools = "tool 1"
            self.merge()
            self.assertTrue(self.ran())
            self.next_topic(f"more {number}")
        self.assertTrue(self.ran())
        Path(f".git/mpx-gates/{check.git('rev-parse', 'HEAD')}-other.json").write_text("")
        self.merge()
        self.assertTrue(self.ran(), "an unreadable result")

    def test_a_failure_of_a_parallel_run_wins(self):
        self.source.side_effect = lambda: check.Results(check.git("rev-parse", "HEAD")).record("failed")
        self.assertTrue(self.ran())
        self.source.side_effect = None
        self.merge()
        self.assertTrue(self.ran())

    def test_settings_outside_the_commit_prevent_reuse(self):
        self.assertTrue(self.ran())
        self.merge()
        self.assertFalse(self.ran())
        for name in (".cargo/config", ".cargo/config.toml", "clippy.toml", ".clippy.toml", "tmp/.cargo/config",
                     "tmp/clippy.toml", "tmp/rustfmt.toml", ".config/rustfmt/rustfmt.toml",
                     "Library/Application Support/rustfmt/.rustfmt.toml"):
            path = self.home / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
            self.assertTrue(self.ran(), name)
            self.assertTrue(self.ran(), "a pass with such a file is never reused")
            path.unlink()
        for key in ("CLIPPY_CONF_DIR", "XCODE_XCCONFIG_FILE", "SDKROOT", "RUSTC_WRAPPER", "CARGO_BUILD_RUSTFLAGS"):
            with patch.dict(os.environ, {key: "/other"}):
                self.assertTrue(self.ran(), key)
                self.assertTrue(self.ran(), "a pass with such a setting is never reused")
        self.assertTrue(self.ran())
        self.assertFalse(self.ran())
        with patch.dict(os.environ, PATH="/session/1:" + os.environ["PATH"]):
            self.assertFalse(self.ran(), "an agent's own folder")
        with patch.object(check, "which", return_value="/session/1/tool"):
            self.assertTrue(self.ran(), "a tool found elsewhere")

    def test_unknown_variables_never_reach_the_gate(self):
        with patch.dict(os.environ, PYTHONPATH="/other", MAKEFLAGS="-i", MPX_CHECK_JOBS="1"):
            self.source.side_effect = lambda: seen.update(os.environ)
            seen = {}
            self.assertTrue(self.ran())
        self.assertFalse({"PYTHONPATH", "MAKEFLAGS"} & seen.keys())
        self.assertEqual(seen["MPX_CHECK_JOBS"], "1")

    def test_without_xcode_every_run_is_a_full_one(self):
        with patch.object(check, "XCODE", self.home / "missing"):
            self.assertTrue(self.ran())
            self.merge()
            self.assertTrue(self.ran())
            self.assertTrue(self.ran())
            with patch.dict(os.environ, DEVELOPER_DIR="/chosen"):
                self.assertTrue(self.ran())
                self.assertFalse(self.ran())

    def test_a_changed_or_missing_tool_keeps_no_result(self):
        def upgrade(): self.tools = "tool 2"
        def passes(): return [path for path in Path(".git/mpx-gates").glob("*") if "passed" in path.read_text()]
        self.source.side_effect = upgrade
        self.assertTrue(self.ran())
        self.assertFalse(passes())
        self.source.side_effect = self.tools = None
        self.assertTrue(self.ran())
        self.assertFalse(passes())
        self.tools = "tool 1"
        self.assertTrue(self.ran())
        self.assertTrue(passes())

    def test_a_checkout_that_moves_during_the_run_fails(self):
        for change in (lambda: self.commit("meanwhile"), lambda: Path("base").write_text("edited")):
            self.source.side_effect = change
            with self.assertRaisesRegex(SystemExit, "checkout changed"):
                self.ran()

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
    # Written out, so that a lane cannot disappear from the gate unnoticed.
    REQUIRED = ["apps", "background", "mac", "offline", "short", "sound", "swift"]

    def setUp(self):
        self.enterContext(patch.dict(os.environ))
        os.environ.pop("MPX_CHECK_JOBS", None)
        self.enterContext(patch.object(check.os, "cpu_count", return_value=10))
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
            self.assertEqual(self.passed(log), self.REQUIRED)
            # The same lanes do overlap, and so collide, when processors are idle
            # or when a lane has waited long enough.
            for idle, clock in ((8, check.time.monotonic), (0.5, iter(range(0, 10**6, 11)).__next__)):
                self.idle.return_value = idle
                with patch.object(check.time, "monotonic", clock), self.assertRaises(SystemExit):
                    check.lanes()
            # Unless the caller asks for one at a time.
            Path("busy").rmdir() if Path("busy").exists() else None
            self.idle.return_value = 8
            log.truncate(0)
            with patch.dict(os.environ, MPX_CHECK_JOBS="1"):
                check.lanes()
            self.assertEqual(self.passed(log), self.REQUIRED)

    @staticmethod
    def passed(log):
        return sorted(re.findall(r"^\0*== (\w+): passed in", log.getvalue(), re.M))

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
                    self.assertEqual(self.passed(log), self.REQUIRED)
                    self.assertIn("PASS mpx/arm64", log.getvalue())


if __name__ == "__main__":
    unittest.main()
