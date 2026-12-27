"""An encrypted deferred-provisioning install never boots the pre-built UKI.

Its first boot unlocks the disk with a key in the initramfs: the provisioning
staging adds it with FILES+= and cryptkey= (the busybox encrypt hook's). The
pre-built UKI was built without the per-machine provisioning key, so it would
ask for a generated passphrase the owner may never have been shown.
"""

import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "configs/airootfs/usr/share/omarchy-iso"))
sys.modules.setdefault(
    "orchestrator.archinstall_adapter",
    types.ModuleType("orchestrator.archinstall_adapter"),
)

from orchestrator import phases_impl  # noqa: E402


class PrebuiltUkiProvisioningTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def test_an_ordinary_install_keeps_the_prebuilt_uki(self):
        self.assertFalse(phases_impl._initramfs_carries_provisioning_key(self.root))

    def test_a_staged_provisioning_key_builds_the_uki_on_the_machine(self):
        ctx = types.SimpleNamespace(target=self.root)
        provisioning = self.root / "var/lib/omarchy/provisioning"
        provisioning.mkdir(parents=True)
        with mock.patch.object(phases_impl, "_provision_encryption_password", return_value="secret"), \
                mock.patch.object(phases_impl, "info", lambda _message: None):
            phases_impl._stage_provisioning_luks_unlock(ctx, provisioning)
        self.assertTrue(phases_impl._initramfs_carries_provisioning_key(self.root))
        dropin = self.root / "etc/limine-entry-tool.d/99-omarchy-provisioning-unlock.conf"
        self.assertIn("cryptkey=rootfs:", dropin.read_text())

    def test_multi_disk_staging_uses_rd_luks_key(self):
        ctx = types.SimpleNamespace(
            target=self.root,
            omarchy_install={"storage": {"luks_uuids": ["uuid-0", "uuid-1"]}},
        )
        provisioning = self.root / "var/lib/omarchy/provisioning"
        provisioning.mkdir(parents=True)
        with mock.patch.object(phases_impl, "_provision_encryption_password", return_value="secret"), \
                mock.patch.object(phases_impl, "info", lambda _message: None):
            phases_impl._stage_provisioning_luks_unlock(ctx, provisioning)
        dropin = self.root / "etc/limine-entry-tool.d/99-omarchy-provisioning-unlock.conf"
        text = dropin.read_text()
        self.assertIn("rd.luks.key=uuid-0=/etc/omarchy/provisioning.key", text)
        self.assertIn("rd.luks.key=uuid-1=/etc/omarchy/provisioning.key", text)
        self.assertNotIn("cryptkey=", text)

    def test_staged_luks_calibration_is_persisted_and_scrubbed_from_factory(self):
        import importlib
        import json

        luks_calibration = importlib.import_module(f"{phases_impl.__package__}.luks_calibration")
        ctx = types.SimpleNamespace(target=self.root)
        provisioning = self.root / "var/lib/omarchy/provisioning"
        provisioning.mkdir(parents=True)
        cal = {
            "schema": 1, "iter_time": 2000, "key_size": 512,
            "iterations": 12, "memory": 1048576, "parallel": 4, "cpus": 8,
        }
        with mock.patch.object(phases_impl, "_provision_encryption_password", return_value="secret"), \
                mock.patch.object(phases_impl, "info", lambda _message: None), \
                mock.patch.object(luks_calibration, "cached_calibration", return_value=cal):
            phases_impl._stage_provisioning_luks_unlock(ctx, provisioning)
        cal_file = provisioning / "luks-calibration.json"
        self.assertTrue(cal_file.is_file())
        self.assertEqual(cal_file.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(cal_file.read_text()), cal)
        phases_impl._scrub_factory_snapshot(self.root)
        self.assertFalse(cal_file.exists())

    def test_single_root_encrypted_partition_gates_fast_staged_format(self):
        # Named as archinstall's PartitionModification names them: the JSON's
        # "btrfs" is btrfs_subvols on the object.
        root_btrfs = types.SimpleNamespace(
            mountpoint=None,
            btrfs_subvols=[
                types.SimpleNamespace(mountpoint=Path("/")),
                types.SimpleNamespace(mountpoint=Path("/home")),
            ],
        )
        srv_part = types.SimpleNamespace(mountpoint=Path("/srv"), btrfs_subvols=[])
        ctx = types.SimpleNamespace(user_configuration={})

        cfg_root_only = types.SimpleNamespace(
            disk_config=types.SimpleNamespace(disk_encryption=types.SimpleNamespace(partitions=[root_btrfs])),
        )
        cfg_multi = types.SimpleNamespace(
            disk_config=types.SimpleNamespace(disk_encryption=types.SimpleNamespace(partitions=[root_btrfs, srv_part])),
        )
        cfg_srv_only = types.SimpleNamespace(
            disk_config=types.SimpleNamespace(disk_encryption=types.SimpleNamespace(partitions=[srv_part])),
        )

        self.assertTrue(phases_impl._single_root_encrypted_partition(ctx, cfg_root_only))
        self.assertFalse(phases_impl._single_root_encrypted_partition(ctx, cfg_multi))
        self.assertFalse(phases_impl._single_root_encrypted_partition(ctx, cfg_srv_only))


if __name__ == "__main__":
    unittest.main()
