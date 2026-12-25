"""Finish screen Tiny-mode choice and arming.

On the last screen of an install, Return reboots into the full desktop while T
(or Down, then Return) arms Tiny mode (~/.local/state/omarchy/tiny) before
rebooting. Because release_target unmounts the target and closes LUKS before
the finish screen invites the user to remove the install medium, the dashboard
probes the target home layout and unlock secret beforehand (using the staged
recovery key on TPM2-enrolled installs, where the bare passphrase slot was
retired) and only reopens LUKS if Tiny is chosen.
"""

import fcntl
import json
import os
import pty
import re
import select
import stat
import struct
import subprocess
import tempfile
import termios
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DASHBOARD = ROOT / "configs/airootfs/usr/local/bin/omarchy-install-dashboard"
SHARE = ROOT / "configs/airootfs/usr/share/omarchy-iso"
PROGRESS_FIXTURE = ROOT / "test/unit/fixtures/progress-icon.sh"

DOWN, UP, DOWN_APP = b"\x1b[B", b"\x1b[A", b"\x1bOB"


def dashboard_defs() -> str:
    lines = []
    for line in DASHBOARD.read_text().splitlines():
        if line == "[[ -e $TTY_PATH ]] || exit 2":
            break
        lines.append(line)
    return "\n".join(lines) + "\n"


class FinishTinyPromptTest(unittest.TestCase):
    def setUp(self):
        self.dir = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (self.dir / "logo.txt").write_text("OMARCHY\n")
        (self.dir / "state.json").write_text("{}\n")
        (self.dir / "defs.sh").write_text(dashboard_defs())

    def run_prompt(self, keys, *, tiny_available="yes"):
        script = f"""
set -euo pipefail
INSTALLER_I18N={SHARE / 'i18n.sh'} \\
  OMARCHY_DASHBOARD_TTY=/dev/tty \\
  OMARCHY_PATH={self.dir} \\
  PROGRESS_ICON={PROGRESS_FIXTURE} \\
  source {self.dir / 'defs.sh'} {self.dir / 'install.log'} {self.dir / 'state.json'} -- true
TINY_AVAILABLE={tiny_available}
FINISH_TOP_ROW=2
reboot_prompt
echo "CHOICE-$REBOOT_CHOICE"
"""
        pid, fd = pty.fork()
        if pid == 0:
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
            os.execvp("bash", ["bash", "-c", script])
        seen = b""
        try:
            seen = self.read_until(fd, b"Reboot Now", seen)
            for key in keys:
                time.sleep(0.15)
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
                self.fail(f"no {marker!r} within {seconds} s; terminal showed {seen[-300:]!r}")
            try:
                seen += os.read(fd, 4096)
            except OSError:
                break
        return seen

    def test_return_reboots_into_full_mode(self):
        choice, seen = self.run_prompt([b"\n"])
        self.assertEqual(choice, "full")
        self.assertIn(b"\x1b[30;42m  Reboot Now  \x1b[0m", seen)
        self.assertIn(b"\x1b[90m...or press T to start in Tiny mode\x1b[0m", seen)

    def test_raw_return_reboots_into_full_mode(self):
        self.assertEqual(self.run_prompt([b"\r"])[0], "full")

    def test_lowercase_t_starts_in_tiny_mode(self):
        self.assertEqual(self.run_prompt([b"t"])[0], "tiny")

    def test_uppercase_t_starts_in_tiny_mode(self):
        self.assertEqual(self.run_prompt([b"T"])[0], "tiny")

    def test_down_then_return_starts_in_tiny_mode(self):
        choice, seen = self.run_prompt([DOWN, b"\n"])
        self.assertEqual(choice, "tiny")
        self.assertIn(b"\x1b[90m  Reboot Now  \x1b[0m", seen)
        self.assertIn(b"\x1b[0m...or press T to start in Tiny mode\x1b[0m", seen)

    def test_application_cursor_down_then_return_starts_in_tiny_mode(self):
        self.assertEqual(self.run_prompt([DOWN_APP, b"\n"])[0], "tiny")

    def test_up_returns_highlight_to_full_mode(self):
        self.assertEqual(self.run_prompt([DOWN, UP, b"\n"])[0], "full")

    def test_down_twice_stays_on_tiny_mode(self):
        self.assertEqual(self.run_prompt([DOWN, DOWN, b"\n"])[0], "tiny")

    def test_other_keys_are_ignored(self):
        self.assertEqual(self.run_prompt([b"x", b" ", b"\x1b", b"\n"])[0], "full")

    def test_when_tiny_unavailable_option_is_hidden_and_t_is_ignored(self):
        choice, seen = self.run_prompt([b"t", b"T", DOWN, b"\n"], tiny_available="no")
        self.assertEqual(choice, "full")
        self.assertNotIn(b"Tiny", seen)


class FinishTinyArmTest(unittest.TestCase):
    def setUp(self):
        self.box = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.bin = self.box / "bin"
        self.target = self.box / "mnt"
        self.mount_dir = self.box / "tiny-mount"
        self.bin.mkdir()
        (self.box / "logo.txt").write_text("OMARCHY\n")
        (self.box / "defs.sh").write_text(dashboard_defs())
        (self.box / "state.json").write_text(json.dumps({"target": str(self.target)}) + "\n")
        self.creds = self.box / "user_credentials.json"
        self.creds.write_text(json.dumps({
            "encryption_password": "secret passphrase",
            "users": [{"username": "dhh"}],
        }) + "\n")
        self.config = self.box / "user_configuration.json"
        self.config.write_text("{}\n")

        # Installed target tree with omarchy-system-tiny, passwd, and user home.
        (self.target / "usr/share/omarchy/bin").mkdir(parents=True)
        tiny_bin = self.target / "usr/share/omarchy/bin/omarchy-system-tiny"
        tiny_bin.write_text("#!/bin/bash\n")
        tiny_bin.chmod(0o755)
        (self.target / "etc").mkdir(parents=True)
        (self.target / "etc/passwd").write_text("dhh:x:1000:1000::/home/dhh:/bin/bash\n")
        (self.target / "home/dhh").mkdir(parents=True)

        # Backing store that the stubbed mount binds into self.mount_dir.
        self.backing = self.box / "backing"
        (self.backing / "dhh").mkdir(parents=True)

        self._write_stub("mountpoint", "exit 0")
        self._write_stub("findmnt", f'echo "/dev/mapper/root[/@home] btrfs rw,subvol=/@home {self.target}/home"')
        self._write_stub("dmsetup", 'echo "CRYPT-LUKS2-abcdef-root"')
        self._write_stub("cryptsetup", f'''
echo "cryptsetup $*" >>"{self.box}/calls"
if [[ $1 == status ]]; then
  echo "/dev/mapper/root is active."
  echo "  device:  /dev/nvme0n1p2"
elif [[ $1 == open ]]; then
  cat >"{self.box}/luks-key-seen"
fi
exit 0
''')
        self._write_stub("mount", f'''
echo "mount $*" >>"{self.box}/calls"
mp="${{@: -1}}"
mkdir -p "$mp"
cp -a "{self.backing}/." "$mp/"
exit 0
''')
        self._write_stub("umount", f'''
echo "umount $*" >>"{self.box}/calls"
mp="${{@: -1}}"
rm -rf "{self.backing}"
mkdir -p "{self.backing}"
cp -a "$mp/." "{self.backing}/"
rm -rf "$mp"
exit 0
''')
        self._write_stub("chown", f'echo "chown $*" >>"{self.box}/calls"\nexit 0')
        self._write_stub("sync", f'echo "sync $*" >>"{self.box}/calls"\nexit 0')

    def _write_stub(self, name: str, body: str) -> None:
        path = self.bin / name
        path.write_text(f"#!/bin/bash\n{body}\n")
        path.chmod(0o755)

    def _run_bash(self, body: str) -> subprocess.CompletedProcess:
        script = f"""
set -euo pipefail
INSTALLER_I18N={SHARE / 'i18n.sh'} \\
  OMARCHY_DASHBOARD_TTY=/dev/null \\
  OMARCHY_PATH={self.box} \\
  PROGRESS_ICON={PROGRESS_FIXTURE} \\
  source {self.box / 'defs.sh'} {self.box / 'install.log'} {self.box / 'state.json'} -- true
{body}
"""
        env = {
            **os.environ,
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "OMARCHY_INSTALL_CREDS": str(self.creds),
            "OMARCHY_INSTALL_CONFIG": str(self.config),
            "OMARCHY_TINY_MOUNT_DIR": str(self.mount_dir),
        }
        return subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)

    def test_standard_luks_btrfs_probe_and_arm(self):
        res = self._run_bash("""
probe_tiny_target
echo "AVAILABLE=$TINY_AVAILABLE SUBVOL=$TINY_HOME_SUBVOL REL=$TINY_HOME_REL DEV=$TINY_LUKS_DEV"
TARGET_RELEASED=yes
arm_tiny_mode
echo "RELEASED=$TARGET_RELEASED"
""")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("AVAILABLE=yes SUBVOL=@home REL=dhh DEV=/dev/nvme0n1p2", res.stdout)
        self.assertIn("RELEASED=yes", res.stdout)
        self.assertEqual((self.box / "luks-key-seen").read_text(), "secret passphrase")
        self.assertTrue((self.backing / "dhh/.local/state/omarchy/tiny").is_file())
        calls = (self.box / "calls").read_text()
        self.assertIn("cryptsetup open --disable-external-tokens --key-file - /dev/nvme0n1p2 omarchy-tiny-arm", calls)
        self.assertIn("mount -t btrfs -o rw,subvol=@home /dev/mapper/omarchy-tiny-arm", calls)
        self.assertIn("chown 1000:1000", calls)
        self.assertIn("cryptsetup close omarchy-tiny-arm", calls)

    def test_tpm2_install_uses_staged_recovery_key(self):
        (self.target / "var/lib/omarchy").mkdir(parents=True)
        (self.target / "var/lib/omarchy/tpm2").write_text("enrolled\n")
        rk_dir = self.target / "home/dhh/.local/state/omarchy"
        rk_dir.mkdir(parents=True)
        (rk_dir / "disk-recovery-key").write_text("ABCD-EFGH-JKLM-NPQR-STUV-WXYZ\n")

        res = self._run_bash("""
probe_tiny_target
echo "AVAILABLE=$TINY_AVAILABLE"
TARGET_RELEASED=yes
arm_tiny_mode
""")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("AVAILABLE=yes", res.stdout)
        self.assertEqual((self.box / "luks-key-seen").read_text(), "ABCD-EFGH-JKLM-NPQR-STUV-WXYZ")
        self.assertTrue((self.backing / "dhh/.local/state/omarchy/tiny").is_file())

    def test_tpm2_install_without_recovery_key_disables_tiny_option(self):
        (self.target / "var/lib/omarchy").mkdir(parents=True)
        (self.target / "var/lib/omarchy/tpm2").write_text("enrolled\n")

        res = self._run_bash('probe_tiny_target; echo "AVAILABLE=$TINY_AVAILABLE"')
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("AVAILABLE=no", res.stdout)

    def test_single_root_subvol_layout(self):
        self._write_stub("findmnt", f'echo "/dev/mapper/root[/@] btrfs rw,subvol=/@ {self.target}"')
        (self.backing / "home/dhh").mkdir(parents=True)

        res = self._run_bash("""
probe_tiny_target
echo "AVAILABLE=$TINY_AVAILABLE SUBVOL=$TINY_HOME_SUBVOL REL=$TINY_HOME_REL"
TARGET_RELEASED=yes
arm_tiny_mode
""")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("AVAILABLE=yes SUBVOL=@ REL=home/dhh", res.stdout)
        self.assertTrue((self.backing / "home/dhh/.local/state/omarchy/tiny").is_file())

    def test_runtime_without_omarchy_system_tiny_disables_option(self):
        (self.target / "usr/share/omarchy/bin/omarchy-system-tiny").unlink()
        # Even an absolute symlink inside the target pointing to a host path must not count.
        (self.target / "usr/bin").mkdir(parents=True)
        (self.target / "usr/bin/omarchy-system-tiny").symlink_to("/bin/true")

        res = self._run_bash('probe_tiny_target; echo "AVAILABLE=$TINY_AVAILABLE"')
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("AVAILABLE=no", res.stdout)

    def test_still_mounted_target_writes_marker_directly(self):
        res = self._run_bash("""
probe_tiny_target
TARGET_RELEASED=no
arm_tiny_mode
""")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertTrue((self.target / "home/dhh/.local/state/omarchy/tiny").is_file())
        calls = (self.box / "calls").read_text() if (self.box / "calls").exists() else ""
        self.assertNotIn("cryptsetup open", calls)
        self.assertNotIn("mount ", calls)

    def test_failed_unmount_downgrades_target_released(self):
        self._write_stub("umount", "exit 1")
        res = self._run_bash("""
probe_tiny_target
TARGET_RELEASED=yes
arm_tiny_mode || true
echo "RELEASED=$TARGET_RELEASED"
""")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("RELEASED=no", res.stdout)

    def test_write_tiny_marker_rejects_symlinks(self):
        outside = self.box / "outside"
        outside.mkdir()
        (self.target / "home/dhh/.local").symlink_to(outside)

        res = self._run_bash(f"""
if write_tiny_marker "{self.target}/home/dhh" 1000 1000; then
  echo "UNEXPECTED-SUCCESS"
else
  echo "REJECTED"
fi
""")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("REJECTED", res.stdout)
        self.assertFalse((outside / "state").exists())


if __name__ == "__main__":
    unittest.main()
