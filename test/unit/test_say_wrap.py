"""say() wraps long installer copy inside the centered logo column.

Without --width, gum style pads only the left edge of each input line, so any
line wider than TERM_WIDTH - PADDING_LEFT overflows the right edge of the
terminal and wraps back to column 0.
"""

import os
import re
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CONFIGURATOR = ROOT / "configs/airootfs/root/configurator"


def function(name: str) -> str:
    match = re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", CONFIGURATOR.read_text(), re.MULTILINE | re.DOTALL)
    if match is None:
        raise AssertionError(f"function {name}() not found in {CONFIGURATOR}")
    return match.group(0)


class SayWrapTest(unittest.TestCase):
    def run_say_stubbed(self, env_vars: dict[str, str], args: str) -> list[str]:
        script = (
            'gum() { printf "%s\\n" "$@"; }\n'
            + function("say")
            + f"say {args}\n"
        )
        res = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", script],
            env={"PATH": "/usr/bin:/bin", **env_vars},
            capture_output=True,
            text=True,
            check=True,
        )
        return res.stdout.splitlines()

    def test_say_caps_width_to_the_logo_column_on_wide_terminals(self):
        argv = self.run_say_stubbed(
            {"TERM_WIDTH": "128", "LOGO_WIDTH": "66", "PADDING_LEFT": "31"},
            '--foreground 1 "Long warning text"',
        )
        self.assertEqual(
            argv,
            ["style", "--padding", "0 0 0 31", "--width", "97", "--foreground", "1", "Long warning text"],
        )

    def test_say_clamps_width_to_term_width_on_narrow_terminals(self):
        argv = self.run_say_stubbed(
            {"TERM_WIDTH": "60", "LOGO_WIDTH": "66", "PADDING_LEFT": "0"},
            '"Long warning text"',
        )
        self.assertEqual(
            argv,
            ["style", "--padding", "0 0 0 0", "--width", "60", "Long warning text"],
        )

    def test_say_falls_back_when_width_variables_are_unset_or_zero(self):
        argv = self.run_say_stubbed({}, '"Fallback text"')
        self.assertEqual(argv, ["style", "--padding", "0 0 0 0", "Fallback text"])

        argv = self.run_say_stubbed({"TERM_WIDTH": "80", "LOGO_WIDTH": "0", "PADDING_LEFT": "0"}, '"Fallback text"')
        self.assertEqual(argv, ["style", "--padding", "0 0 0 0", "--width", "80", "Fallback text"])

    def test_say_wraps_real_gum_output_without_overflowing_the_column(self):
        gum = shutil.which("gum")
        if not gum:
            if os.environ.get("CI"):
                self.fail("gum must be installed in CI so real wrapping is verified")
            self.skipTest("gum is not installed")
        msg = (
            "Where this Omarchy can, systemd-boot and its settings go on that "
            "partition beside Windows' own files, which stay as they are, and "
            "Windows is in Omarchy's boot menu."
        )
        script = function("say") + 'say "$MSG"\n'
        res = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", script],
            env={
                "PATH": f"{Path(gum).parent}:/usr/bin:/bin",
                "TERM_WIDTH": "128",
                "LOGO_WIDTH": "66",
                "PADDING_LEFT": "31",
                "MSG": msg,
            },
            capture_output=True,
            text=True,
            check=True,
        )
        lines = res.stdout.splitlines()
        self.assertGreater(len(lines), 1, "long prose should wrap onto multiple lines")
        for line in lines:
            self.assertLessEqual(len(line), 97, f"line overflowed column width: {line!r}")
            self.assertTrue(line.startswith(" " * 31), f"wrapped line lost left padding: {line!r}")


if __name__ == "__main__":
    unittest.main()
