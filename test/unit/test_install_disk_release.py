#!/usr/bin/python

"""Releasing the install disk before archinstall partitions it.

omarchy-iso-cleanup-disk refuses when something still holds the disk, and its
last line says what. The installer has to put that line on the failure screen
rather than the "returned non-zero exit status 1" a bare check=True gives.
Nothing may wipe the disk before the last check that can refuse the install.
These tests put stand-in cleanup scripts on PATH, so the real command capture
runs.
"""

import copy
import json
import os
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(ROOT / "configs/airootfs/usr/share/omarchy-iso"))

# phases_impl imports the archinstall adapter at module scope, which pulls in
# the archinstall library that only exists on the live ISO.
sys.modules.setdefault(
    "orchestrator.archinstall_adapter",
    types.ModuleType("orchestrator.archinstall_adapter"),
)

from archinstall_fakes import adapter  # noqa: E402
from orchestrator import phases_impl  # noqa: E402

FULL_DISK = {
    "disk_config": {
        "device_modifications": [{"device": "/dev/vda", "wipe": True}],
        "disk_encryption": {"encryption_type": "luks", "partitions": ["root"]},
    },
}


class InstallDiskReleaseTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.bin_dir = Path(self.tmp.name)
        path = mock.patch.dict(os.environ, {"PATH": f"{self.bin_dir}:{os.environ['PATH']}"})
        path.start()
        self.addCleanup(path.stop)
        self.arch = mock.Mock()
        self.verify = mock.Mock()
        patches = [
            mock.patch.object(phases_impl, "arch", self.arch, create=True),
            mock.patch.object(phases_impl, "_stage_qualcomm_firmware"),
            mock.patch.object(phases_impl, "_start_target_keyring_init"),
            mock.patch.object(phases_impl, "verify_install_medium", self.verify),
            mock.patch.object(phases_impl, "verify_root_image_layout"),
        ]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)

    def cleanup_script(self, body: str) -> None:
        script = self.bin_dir / "omarchy-iso-cleanup-disk"
        script.write_text(f"#!/bin/sh\n{body}\n")
        script.chmod(0o755)

    def ctx(self):
        return types.SimpleNamespace(
            is_protected=False,
            user_configuration=copy.deepcopy(FULL_DISK),
            user_credentials={"encryption_password": "pw"},
            omarchy_install={},
            arch_config_path=Path("/root/user_configuration.json"),
            creds_path=Path("/root/user_credentials.json"),
            state={},
        )

    def prepare(self):
        ctx = self.ctx()
        phases_impl.prepare_live(ctx)
        phases_impl.prepare_install_target(ctx)

    def test_bad_media_stops_before_wiping_existing_signatures(self):
        marker = self.bin_dir / "cleanup-ran"
        self.cleanup_script(f'touch "{marker}"')
        self.verify.side_effect = RuntimeError("corrupt install medium")
        with self.assertRaisesRegex(RuntimeError, "corrupt"):
            self.prepare()
        self.assertFalse(marker.exists())

    def test_an_unencrypted_install_stops_before_wiping_existing_signatures(self):
        marker = self.bin_dir / "cleanup-ran"
        self.cleanup_script(f'touch "{marker}"')
        ctx = self.ctx()
        del ctx.user_configuration["disk_config"]["disk_encryption"]
        with self.assertRaisesRegex(RuntimeError, "every install is encrypted"):
            phases_impl.prepare_live(ctx)
            phases_impl.prepare_install_target(ctx)
        self.assertFalse(marker.exists())

    def test_a_config_archinstall_refuses_stops_before_wiping_existing_signatures(self):
        marker = self.bin_dir / "cleanup-ran"
        self.cleanup_script(f'touch "{marker}"')
        self.arch.load_arch_config.side_effect = SystemExit(1)
        with self.assertRaises(SystemExit):
            self.prepare()
        self.assertFalse(marker.exists())

    def test_oversized_bios_partition_stops_before_wiping_existing_signatures(self):
        marker = self.bin_dir / "cleanup-ran"
        self.cleanup_script(f'touch "{marker}"')
        ctx = self.ctx()
        ctx.arch_config_path = self.bin_dir / "config.json"
        ctx.arch_config_path.write_text(json.dumps(ctx.user_configuration))

        root = mock.Mock()
        root.exists.return_value = root.is_delete.return_value = False
        root.start.convert.return_value.value = 4196352
        root.length.convert.return_value.value = 7809837056
        mod = mock.Mock(wipe=True, partitions=[root])
        mod.device.device_info.path = Path("/dev/vda")
        mod.device.device_info.sector_size = 512
        handler = mock.Mock()
        handler.return_value.config.disk_config.device_modifications = [mod]

        with adapter({
            "archinstall.lib.args": {"ArchConfigHandler": handler},
            "archinstall.lib.mirror.mirror_handler": {"MirrorListHandler": mock.Mock()},
            "archinstall.lib.hardware": {"SysInfo": types.SimpleNamespace(has_uefi=lambda: False)},
        }) as arch, mock.patch.object(phases_impl, "arch", arch):
            with self.assertRaisesRegex(RuntimeError, "/dev/vda.*legacy BIOS.*UEFI"):
                phases_impl.prepare_live(ctx)
                phases_impl.prepare_install_target(ctx)
        self.assertFalse(marker.exists())

    def test_a_held_disk_stops_with_what_holds_it(self):
        self.cleanup_script(
            'echo "Cleaning up existing holders on install disk: $1"\n'
            'echo "/dev/vda is still in use and cannot be partitioned (vda2 is held by md127)."\n'
            "exit 1"
        )

        with self.assertRaises(RuntimeError) as raised:
            self.prepare()

        self.assertEqual(
            str(raised.exception),
            "/dev/vda is still in use and cannot be partitioned (vda2 is held by md127).",
        )

    def test_a_silent_failure_still_names_the_disk(self):
        self.cleanup_script("exit 1")

        with self.assertRaises(RuntimeError) as raised:
            self.prepare()

        self.assertEqual(str(raised.exception), "Could not release /dev/vda")

    def test_a_released_disk_goes_on(self):
        marker = self.bin_dir / "cleanup-ran"
        self.cleanup_script(f'echo "$1" >>"{marker}"')

        self.prepare()

        self.assertEqual(marker.read_text(), "/dev/vda\n")


if __name__ == "__main__":
    unittest.main()
