"""Unit runner strict-skip enforcement for shell and Python test suites."""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
UNIT_ALL = ROOT / "test/all"
UNIT_PYTHON = ROOT / "test/unit-python.py"


class UnitRunnerStrictSkipsTest(unittest.TestCase):
    def _clean_env(self, **extra):
        env = {k: v for k, v in os.environ.items() if k not in ("CI", "GITHUB_ACTIONS")}
        env.update(extra)
        return env

    def _make_repo(self, directory: Path) -> Path:
        test_dir = directory / "test"
        unit_dir = test_dir / "unit"
        unit_dir.mkdir(parents=True)
        shutil.copy2(UNIT_ALL, test_dir / "all")
        shutil.copy2(UNIT_PYTHON, test_dir / "unit-python.py")
        return unit_dir

    def test_python_runner_enforces_strict_skips(self):
        with tempfile.TemporaryDirectory() as tmp:
            unit_dir = Path(tmp)
            (unit_dir / "test_sample.py").write_text(
                "import unittest\n"
                "class Sample(unittest.TestCase):\n"
                "    def test_ok(self):\n"
                "        self.assertTrue(True)\n"
                "    def test_skipped(self):\n"
                "        self.skipTest('missing tool')\n"
            )
            relaxed = subprocess.run(
                [sys.executable, str(UNIT_PYTHON), str(unit_dir)],
                capture_output=True,
                text=True,
                env=self._clean_env(),
            )
            self.assertEqual(relaxed.returncode, 0, relaxed.stdout + relaxed.stderr)
            self.assertIn("1 passed, 0 failed, 0 errors, 1 skipped (total 2)", relaxed.stdout)
            self.assertIn("# SKIP: test_sample.Sample.test_skipped: missing tool", relaxed.stderr)

            strict = subprocess.run(
                [sys.executable, str(UNIT_PYTHON), "--strict-skips", str(unit_dir)],
                capture_output=True,
                text=True,
                env=self._clean_env(),
            )
            self.assertNotEqual(strict.returncode, 0)
            self.assertIn("1 skipped Python unit test(s) forbidden in strict mode", strict.stderr)

    def test_python_runner_counts_subtest_failures_and_rejects_empty_suite(self):
        with tempfile.TemporaryDirectory() as tmp:
            empty_dir = Path(tmp) / "empty"
            empty_dir.mkdir()
            empty = subprocess.run(
                [sys.executable, str(UNIT_PYTHON), str(empty_dir)],
                capture_output=True,
                text=True,
                env=self._clean_env(),
            )
            self.assertNotEqual(empty.returncode, 0)
            self.assertIn("no Python unit tests discovered", empty.stderr)

            sub_dir = Path(tmp) / "sub"
            sub_dir.mkdir()
            (sub_dir / "test_sub.py").write_text(
                "import unittest\n"
                "class Sub(unittest.TestCase):\n"
                "    def test_multi(self):\n"
                "        for i in (1, 2):\n"
                "            with self.subTest(i=i):\n"
                "                self.fail('boom')\n"
            )
            failed = subprocess.run(
                [sys.executable, str(UNIT_PYTHON), str(sub_dir)],
                capture_output=True,
                text=True,
                env=self._clean_env(),
            )
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("0 passed, 2 failed, 0 errors, 0 skipped (total 1)", failed.stdout)

    def test_all_enforces_strict_skips_for_shell_and_ci_env(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            unit_dir = self._make_repo(repo)
            (unit_dir / "sample-test.sh").write_text(
                "#!/bin/bash\n"
                "echo 'ok - test description mentions skipped feature'\n"
                "echo 'SKIP: sample tool is not installed'\n"
                "echo 'ok 1 - fixture # SKIP no tool'\n"
            )
            (unit_dir / "test_ok.py").write_text(
                "import unittest\n"
                "class Ok(unittest.TestCase):\n"
                "    def test_ok(self):\n"
                "        self.assertTrue(True)\n"
            )

            relaxed = subprocess.run(
                ["bash", str(repo / "test/all")],
                capture_output=True,
                text=True,
                env=self._clean_env(),
            )
            self.assertEqual(relaxed.returncode, 0, relaxed.stdout + relaxed.stderr)
            self.assertIn("shell unit summary: 1 files ran, 2 skipped", relaxed.stdout)

            strict_flag = subprocess.run(
                ["bash", str(repo / "test/all"), "--strict-skips"],
                capture_output=True,
                text=True,
                env=self._clean_env(),
            )
            self.assertNotEqual(strict_flag.returncode, 0)
            self.assertIn("2 skipped shell unit test(s) forbidden in strict mode", strict_flag.stderr)

            strict_ci = subprocess.run(
                ["bash", str(repo / "test/all")],
                capture_output=True,
                text=True,
                env=self._clean_env(CI="true"),
            )
            self.assertNotEqual(strict_ci.returncode, 0)
            self.assertIn("2 skipped shell unit test(s) forbidden in strict mode", strict_ci.stderr)

    def test_all_ignores_non_skip_lines_and_rejects_empty_shell_suite(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            unit_dir = self._make_repo(repo)
            empty = subprocess.run(
                ["bash", str(repo / "test/all")],
                capture_output=True,
                text=True,
                env=self._clean_env(),
            )
            self.assertNotEqual(empty.returncode, 0)
            self.assertIn("no shell unit tests discovered", empty.stderr)

            (unit_dir / "sample-test.sh").write_text(
                "#!/bin/bash\n"
                "echo 'ok - free-space install skips throwaway mkfs.btrfs'\n"
                "echo '=== Summary: 1 passed, 0 failed, 0 skipped ==='\n"
                "echo '0 tests skipped: none'\n"
            )
            (unit_dir / "test_ok.py").write_text(
                "import unittest\n"
                "class Ok(unittest.TestCase):\n"
                "    def test_ok(self):\n"
                "        self.assertTrue(True)\n"
            )
            strict = subprocess.run(
                ["bash", str(repo / "test/all"), "--strict-skips"],
                capture_output=True,
                text=True,
                env=self._clean_env(),
            )
            self.assertEqual(strict.returncode, 0, strict.stdout + strict.stderr)
            self.assertIn("shell unit summary: 1 files ran, 0 skipped", strict.stdout)
