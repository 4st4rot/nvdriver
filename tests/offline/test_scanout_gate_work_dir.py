#!/usr/bin/env python3
"""Offline tests for the scanout gate work-directory hardening."""
from __future__ import annotations

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "scanout-retest.sh"


class TestWorkDir(unittest.TestCase):
    def run_gate(self, *args: str) -> subprocess.CompletedProcess[str]:
        command = ["bash", str(SCRIPT), "--card", "/nonexistent/drm", "--probe-only", *args]
        return subprocess.run(command, capture_output=True, text=True)

    def test_rejects_symlinked_work_dir(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            real = root / "real"
            real.mkdir(mode=0o700)
            link = root / "link"
            link.symlink_to(real)
            proc = self.run_gate("--work", str(link))
            self.assertEqual(proc.returncode, 2, proc.stderr)
            self.assertIn("contains a symlink", proc.stderr)
            self.assertFalse((real / "verdict.txt").exists())

    def test_rejects_non_empty_work_dir(self):
        with tempfile.TemporaryDirectory() as td:
            work = Path(td) / "work"
            work.mkdir(mode=0o700)
            (work / "leftover").write_text("x")
            proc = self.run_gate("--work", str(work))
            self.assertEqual(proc.returncode, 2, proc.stderr)
            self.assertIn("must be empty", proc.stderr)

    def test_rejects_relative_work_dir(self):
        proc = self.run_gate("--work", "relative-work")
        self.assertEqual(proc.returncode, 2, proc.stderr)
        self.assertIn("must be an absolute path", proc.stderr)


if __name__ == "__main__":
    unittest.main()
