"""Just try is on the welcome screen: Space tries, or Down, then Return.

The boot menus read keys through the firmware, which drives only keyboards
that speak the USB boot protocol: a wired Apple Magic Keyboard reached nothing
in GRUB. So the welcome, where Linux reads the keyboard, offers it, in a faded
line under Start Install. Down and Up move the highlight between the two and
Return starts the highlighted one; Return alone installs. Arrows come as
escape sequences, ESC [ B on the console and in kmscon, ESC O B in application
cursor mode. Tested by running the configurator's own greeter in a
pseudo-terminal and typing the keys' bytes.
"""

import os
import pty
import re
import select
import struct
import tempfile
import fcntl
import termios
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CONFIGURATOR = ROOT / "configs/airootfs/root/configurator"
SHARE = ROOT / "configs/airootfs/usr/share/omarchy-iso"

DOWN, UP, DOWN_APP = b"\x1b[B", b"\x1b[A", b"\x1bOB"


def function(name: str) -> str:
    return re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", CONFIGURATOR.read_text(), re.MULTILINE | re.DOTALL).group(0)


SCRIPT = f"""
source {SHARE / 'i18n.sh'}; i18n_load en
LOGO_WIDTH=10
gum() {{ echo "LOGO"; }}
ttfx() {{ sleep 30; }}
{function('measure_terminal')}
{function('try_available')}
{function('greeter_choices')}
{function('greeter')}
greeter
echo "CHOICE-$greeter_choice"
"""


class GreeterChoiceTest(unittest.TestCase):
    def setUp(self):
        self.dir = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (self.dir / "logo.txt").write_text("LOGO-LOGO-\n")
        self.layer = self.dir / "omarchy-try.sfs"

    def run_greeter(self, keys, layer=True, extra_env=None):
        if layer:
            self.layer.touch()
        pid, fd = pty.fork()
        if pid == 0:
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
            os.environ["LOGO_PATH"] = str(self.dir / "logo.txt")
            os.environ["TRY_LAYER"] = str(self.layer)
            os.environ["LIVE_HW_PLATFORM"] = str(self.dir / "hw-platform")
            os.environ["OMARCHY_GREETER_READY_FILE"] = str(self.dir / "greeter-ready")
            if extra_env:
                os.environ.update(extra_env)
            os.execvp("bash", ["bash", "-c", SCRIPT])
        seen = b""
        try:
            seen = self.read_until(fd, b"Start Install", seen)
            for key in keys:
                time.sleep(0.3)
                os.write(fd, key)
            seen = self.read_until(fd, b"CHOICE-", seen)
            deadline = time.monotonic() + 5
            while not re.search(rb"CHOICE-\w+\r?\n", seen) and time.monotonic() < deadline:
                seen = self.read_until(fd, b"\n", seen)
        finally:
            try:
                os.kill(pid, 9)
            except ProcessLookupError:
                pass
            os.waitpid(pid, 0)
            os.close(fd)
        return re.search(rb"CHOICE-(\w+)", seen).group(1).decode(), seen

    def read_until(self, fd, marker, seen=b"", seconds=10):
        deadline = time.monotonic() + seconds
        while marker not in seen:
            ready, _, _ = select.select([fd], [], [], max(0, deadline - time.monotonic()))
            if not ready:
                self.fail(f"no {marker!r} within {seconds} s; the terminal showed {seen[-300:]!r}")
            try:
                seen += os.read(fd, 4096)
            except OSError:
                break
        return seen

    def test_return_installs(self):
        choice, seen = self.run_greeter([b"\n"])
        self.assertEqual(choice, "install")
        # Start Install in the text colour, plain to see; the Space line under
        # it as subdued subtext.
        self.assertIn(b"\x1b[0mPress Return to Start Install", seen)
        self.assertIn(b"\x1b[90m...or press Space just to try", seen)

    def test_a_raw_return_installs_too(self):
        self.assertEqual(self.run_greeter([b"\r"])[0], "install")

    def test_space_tries(self):
        self.assertEqual(self.run_greeter([b" "])[0], "try")

    def test_down_then_return_tries(self):
        choice, seen = self.run_greeter([DOWN, b"\n"])
        self.assertEqual(choice, "try")
        # The highlight moved: the Space line in Start Install's style.
        self.assertIn(b"\x1b[90mPress Return to Start Install", seen)
        self.assertIn(b"\x1b[0m...or press Space just to try", seen)

    def test_application_cursor_mode_down_tries(self):
        self.assertEqual(self.run_greeter([DOWN_APP, b"\n"])[0], "try")

    def test_up_goes_back_to_install(self):
        self.assertEqual(self.run_greeter([DOWN, UP, b"\n"])[0], "install")

    def test_down_stops_at_just_try(self):
        self.assertEqual(self.run_greeter([DOWN, DOWN, b"\n"])[0], "try")

    def test_other_keys_choose_nothing(self):
        self.assertEqual(self.run_greeter([b"x", b"\x1b", b"\n"])[0], "install")

    def test_media_without_try_offer_only_install(self):
        choice, seen = self.run_greeter([b" ", DOWN, b"\n"], layer=False)
        self.assertEqual(choice, "install")
        self.assertNotIn(b"Space", seen)

    def detector(self, platform):
        script = self.dir / "hw-platform"
        script.write_text(f"#!/bin/bash\necho {platform}\n")
        script.chmod(0o755)
        return {"LIVE_HW_PLATFORM": str(script)}

    def test_thor_medium_offers_only_install(self):
        # Try's root image has none of the Thor firmware or graphics userspace.
        choice, seen = self.run_greeter([b" ", DOWN, b"\n"], extra_env=self.detector("aarch64-thor"))
        self.assertEqual(choice, "install")
        self.assertNotIn(b"Space", seen)

    def test_other_boards_keep_the_try_offer(self):
        choice, _ = self.run_greeter([b" "], extra_env=self.detector("aarch64"))
        self.assertEqual(choice, "try")


    def test_greeter_signals_ready_marker_after_drawing_logo(self):
        marker = self.dir / "run" / "greeter-ready"
        choice, _ = self.run_greeter([b"\r"], extra_env={"OMARCHY_GREETER_READY_FILE": str(marker)})
        self.assertEqual(choice, "install")
        self.assertTrue(marker.is_file())


if __name__ == "__main__":
    unittest.main()
