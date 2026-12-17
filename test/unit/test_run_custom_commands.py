"""Unit tests for the orchestrator's run_custom_commands phase.

The phase touches the target only through mount, the shared target setup
runner and one directory, so the tests run it against a temp directory with
subprocess.run and the runner recorded and the drive's mount faked.
"""

import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from subprocess import CompletedProcess
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "configs/airootfs/usr/share/omarchy-iso"))

# phases_impl imports the archinstall adapter at module scope, which pulls in
# the archinstall library that only exists on the live ISO. run_custom_commands
# never touches it, so stub the adapter out before the import.
sys.modules.setdefault("orchestrator.archinstall_adapter", types.ModuleType("orchestrator.archinstall_adapter"))

from orchestrator import phases_impl  # noqa: E402


class RunCustomCommandsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.target = Path(self.tmp.name) / "target"
        self.target.mkdir()
        self.drive = Path(self.tmp.name) / "run-cidata"
        self.drive.mkdir()
        self.mountpoint = self.target / "root" / "cidata"
        self.drive_mounted = True
        self.calls = []
        self.fail_on = None

        self.boot_loader = "limine"
        for name, replacement in (("info", None), ("_join_target_keyring_init", lambda ctx: self.calls.append("keyring")),
                                  ("_join_efi_boot_register", lambda ctx: self.calls.append("efi")),
                                  ("_run_target_setup_command", self.fake_target_command)):
            patch = mock.patch.object(phases_impl, name, side_effect=replacement)
            patch.start()
            self.addCleanup(patch.stop)

        run_patch = mock.patch.object(phases_impl.subprocess, "run", side_effect=self.fake_run)
        run_patch.start()
        self.addCleanup(run_patch.stop)

        ismount_patch = mock.patch.object(phases_impl.os.path, "ismount", side_effect=lambda path: self.drive_mounted and Path(path) == self.drive)
        ismount_patch.start()
        self.addCleanup(ismount_patch.stop)

    def fake_run(self, cmd, **kwargs):
        self.calls.append(cmd)
        return CompletedProcess(cmd, 0)

    def fake_target_command(self, ctx, cmd, **kwargs):
        self.calls.append((cmd, kwargs) if kwargs else cmd)
        if cmd[-1] == self.fail_on:
            raise subprocess.CalledProcessError(7, cmd)

    def run_phase(self, commands=None):
        config = {} if commands is None else {"custom_commands": commands}
        ctx = types.SimpleNamespace(target=self.target, user_configuration=config, cidata_dir=self.drive,
                                    omarchy_install={}, is_protected=False,
                                    state={"boot_loader": self.boot_loader, "boot_esp_mount": "/boot"})
        phases_impl.run_custom_commands(ctx)

    def command(self, command):
        return ["env", "-u", "MISE_OFFLINE", "CIDATA=/root/cidata", "/bin/bash", "-c", command]

    def test_no_commands_is_a_no_op(self):
        self.run_phase()
        self.run_phase(commands=[])
        self.assertEqual(self.calls, [])

    def test_runs_each_command_in_order_with_the_drive_mounted_read_only(self):
        self.run_phase(commands=["echo one", "echo two"])
        self.assertEqual(self.calls, [
            "keyring",
            "efi",
            ["mount", "--bind", "-o", "ro", str(self.drive), str(self.mountpoint)],
            self.command("echo one"),
            self.command("echo two"),
            ["umount", str(self.mountpoint)],
        ])
        self.assertFalse(self.mountpoint.exists())

    def test_without_a_mounted_drive_the_commands_still_run(self):
        self.drive_mounted = False
        self.run_phase(commands=["echo one"])
        self.assertEqual(self.calls, ["keyring", "efi", self.command("echo one")])

    def test_a_failing_command_fails_the_install_and_unmounts_the_drive(self):
        self.fail_on = "false"
        with self.assertRaisesRegex(RuntimeError, "custom command 1 exited with status 7"):
            self.run_phase(commands=["false", "echo never"])
        self.assertEqual(self.calls[3:], [self.command("false"), ["umount", str(self.mountpoint)]])
        self.assertFalse(self.mountpoint.exists())

    def test_a_failed_boot_entry_registration_stops_before_the_drive_is_mounted(self):
        with mock.patch.object(phases_impl, "_join_efi_boot_register", side_effect=RuntimeError("efibootmgr failed")):
            with self.assertRaisesRegex(RuntimeError, "efibootmgr failed"):
                self.run_phase(commands=["echo one"])
        self.assertEqual(self.calls, ["keyring"])
        self.assertFalse(self.mountpoint.exists())

    def test_on_systemd_boot_the_commands_run_with_the_boot_store_mounted(self):
        self.boot_loader = "systemd-boot"
        self.run_phase(commands=["echo one"])
        command, kwargs = self.calls[3]
        self.assertEqual(command[:4], ["env", "OMARCHY_BOOT_ESP=/boot", "/bin/bash", "-c"])
        self.assertIn("mount /var/lib/omarchy/boot", command[4])
        self.assertEqual(command[-len(self.command("echo one")):], self.command("echo one"))
        self.assertEqual(kwargs, {"private_mounts": True})

    def test_rejects_anything_but_a_list_of_strings(self):
        for commands in ("echo one", [["echo", "one"]], {"cmd": "echo"}):
            with self.subTest(commands=commands):
                with self.assertRaises(RuntimeError):
                    self.run_phase(commands=commands)
        self.assertEqual(self.calls, [])


if __name__ == "__main__":
    unittest.main()
