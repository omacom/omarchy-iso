#!/usr/bin/env python3
"""Run test/unit/test_*.py, report skips separately, and fail on skips when strict."""

import argparse
import sys
import unittest
from pathlib import Path


class _CountingTextTestResult(unittest.TextTestResult):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.passed = 0

    def addSuccess(self, test):
        super().addSuccess(test)
        self.passed += 1


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--strict-skips", action="store_true", help="Fail if any test is skipped.")
    parser.add_argument("unit_dir", type=Path, help="Path to test/unit.")
    args = parser.parse_args(argv)

    suite = unittest.defaultTestLoader.discover(
        start_dir=str(args.unit_dir),
        top_level_dir=str(args.unit_dir),
    )
    result = unittest.TextTestRunner(resultclass=_CountingTextTestResult).run(suite)
    skipped = len(result.skipped)
    print(
        f"python unit summary: {result.passed} passed, {len(result.failures)} failed, "
        f"{len(result.errors)} errors, {skipped} skipped (total {result.testsRun})"
    )
    for test, reason in result.skipped:
        print(f"# SKIP: {test.id()}: {reason}", file=sys.stderr)
    if not result.wasSuccessful():
        return 1
    if result.testsRun == 0 and not skipped:
        print(f"FAIL: no Python unit tests discovered in {args.unit_dir}", file=sys.stderr)
        return 1
    if args.strict_skips and skipped:
        print(f"FAIL: {skipped} skipped Python unit test(s) forbidden in strict mode", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
