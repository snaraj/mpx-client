"""Exercise the gate's lanes with synthetic commands."""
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
