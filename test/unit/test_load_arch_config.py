"""Unit tests for the disk checks in load_arch_config (archinstall_adapter).

archinstall's DiskLayoutConfiguration.parse_arg silently skips any
device_modification whose path isn't in DeviceHandler's map, leaving
FilesystemHandler with nothing to partition so the install fills the live
ISO's tmpfs root. load_arch_config must fail immediately when a configured
disk disappears during parsing.
"""

import json
import sys
import tempfile
import types
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from archinstall_fakes import adapter  # noqa: E402


_SECTORS = object()


def _make_mod(device_path: str, *, wipe=True, sector_size=512, partitions=()):
    return types.SimpleNamespace(
        wipe=wipe,
        partitions=partitions,
        device=types.SimpleNamespace(
            device_info=types.SimpleNamespace(path=Path(device_path), sector_size=sector_size),
        ),
    )


class LoadArchConfigTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        self.creds_path = self.dir / "creds.json"
        self.creds_path.write_text("{}\n")

    def _write_config(self, config: dict) -> Path:
        path = self.dir / "archinstall-user_configuration.json"
        path.write_text(json.dumps(config))
        return path

    def _load(self, config: dict, parsed_devices: list | None, *, uefi=True):
        config_path = self._write_config(config)
        disk_config = (
            None
            if parsed_devices is None
            else types.SimpleNamespace(device_modifications=parsed_devices)
        )

        class FakeHandler:
            def __init__(self):
                self.config = types.SimpleNamespace(disk_config=disk_config)

        with adapter({
            "archinstall.lib.args": {"ArchConfigHandler": FakeHandler},
            "archinstall.lib.models.device": {"Unit": types.SimpleNamespace(sectors=_SECTORS)},
            "archinstall.lib.hardware": {"SysInfo": types.SimpleNamespace(has_uefi=lambda: uefi)},
        }) as arch:
            return arch.load_arch_config(config_path, self.creds_path)

    def test_dropped_device_raises(self):
        config = {"disk_config": {"device_modifications": [{"device": "/dev/nvme0n1", "wipe": True}]}}
        with self.assertRaisesRegex(RuntimeError, r"archinstall dropped configured install device\(s\): /dev/nvme0n1"):
            self._load(config, parsed_devices=[])

    def test_partially_dropped_devices_names_only_missing(self):
        config = {
            "disk_config": {
                "device_modifications": [
                    {"device": "/dev/nvme0n1", "wipe": True},
                    {"device": "/dev/nvme1n1", "wipe": True},
                ]
            }
        }
        with self.assertRaisesRegex(RuntimeError, r"archinstall dropped configured install device\(s\): /dev/nvme1n1"):
            self._load(config, parsed_devices=[_make_mod("/dev/nvme0n1")])

    def test_all_configured_devices_loaded_succeeds(self):
        config = {"disk_config": {"device_modifications": [{"device": "/dev/nvme0n1", "wipe": True}]}}
        handler = self._load(config, parsed_devices=[_make_mod("/dev/nvme0n1")])
        self.assertEqual(len(handler.config.disk_config.device_modifications), 1)

    def test_bios_checks_planned_partition_starts_and_lengths_in_sectors(self):
        def size(byte_count):
            def convert(unit, sector_size):
                self.assertIs(unit, _SECTORS)
                return types.SimpleNamespace(value=(byte_count + sector_size - 1) // sector_size)

            return types.SimpleNamespace(convert=convert)

        def partition(start, length):
            return types.SimpleNamespace(
                start=size(start), length=size(length), exists=lambda: False, is_delete=lambda: False
            )

        def load(start, length, *, sector_size=512, wipe=True, uefi=False):
            boot = partition(1024**2, 2 * 1024**3)
            mod = _make_mod("/dev/sda", wipe=wipe, sector_size=sector_size, partitions=[boot, partition(start, length)])
            config = {"disk_config": {"device_modifications": [{"device": "/dev/sda", "wipe": wipe}]}}
            self._load(config, [mod], uefi=uefi)

        # The 4 TB SSD in omacom/omarchy#2747, after the boot partition.
        start, length = 4196352 * 512, 7809837056 * 512
        with self.assertRaisesRegex(RuntimeError, r"/dev/sda.*UEFI"):
            load(start, length)
        load(start, length, uefi=True)
        load(start, length, sector_size=4096)
        load(start, length, wipe=False)

        # MBR stores start and length separately, not the last sector.
        load(start, (2**32 - 2048) * 512)  # Largest MiB-aligned length.
        limit = (2**32 - 1) * 512
        load(start, limit)
        with self.assertRaisesRegex(RuntimeError, "UEFI"):
            load(start, limit + 512)
        with self.assertRaisesRegex(RuntimeError, "UEFI"):
            load(limit + 512, 1024**3)

    def test_pre_mounted_config_without_device_modifications_succeeds(self):
        config = {"disk_config": {"config_type": "pre_mounted_config", "mountpoint": "/mnt"}}
        handler = self._load(config, parsed_devices=[])
        self.assertEqual(handler.config.disk_config.device_modifications, [])


if __name__ == "__main__":
    unittest.main()
