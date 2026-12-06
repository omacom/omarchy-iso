"""The filesystem-step wrapper in archinstall_adapter.

It runs against stand-ins that record what it does to them: mkfs.btrfs gets -K
only when the filesystem is a throwaway, every other filesystem and every
other case is left alone, each piece is timed, and the patched names are put
back exactly, also when the step raises. parted's commit is followed by a
settle and a wait for the disk's partition nodes, which udevd's re-read of
the new table removes and adds back while archinstall is about to wipefs them.
"""

import os
import re
import sys
import tempfile
import threading
import types
import unittest
from contextlib import contextmanager
from pathlib import Path
from unittest import mock

# The helper sits next to this file; unittest discovery does not always put
# this directory on the path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from archinstall_fakes import adapter  # noqa: E402


class FsType:
    def __init__(self, value): self.value = value
    def __eq__(self, other): return isinstance(other, FsType) and other.value == self.value
    def __hash__(self): return hash(self.value)


class FilesystemType:
    BTRFS = FsType("btrfs")
    FAT32 = FsType("fat32")


class DeviceHandler:
    def __init__(self): self.calls = []
    def partition(self, mod): self.calls.append(("partition", mod))
    def create_btrfs_volumes(self, part, enc_conf=None): self.calls.append(("subvolumes", part))
    def format(self, fs_type, path, additional_parted_options=[]):
        self.calls.append(("format", fs_type.value, str(path), list(additional_parted_options)))


class Luks2:
    def encrypt(self, iter_time=0): return "key"
    def unlock(self, key_file=None): return None
    def lock(self): return None


def _udev_sync():
    return None


class Disk:
    """parted.Disk: commit() writes the table, and the re-read it sets off
    removes the partition nodes and creates them again reread seconds
    later (never, with None)."""

    def __init__(self, device, nodes, reread=0.3):
        self.device = types.SimpleNamespace(path=device)
        self.partitions = [types.SimpleNamespace(path=str(node)) for node in nodes]
        self.reread, self.rereads = reread, []

    def commit(self):
        for partition in self.partitions:
            Path(partition.path).unlink(missing_ok=True)
        if self.reread is not None:
            timer = threading.Timer(self.reread, lambda: [Path(p.path).touch() for p in self.partitions])
            timer.start()
            self.rereads.append(timer)
        return True


def archinstall_partition(disk):
    """The end of archinstall's device_handler.partition(): commit, then
    wipefs every new partition."""
    disk.commit()
    for partition in disk.partitions:
        if not Path(partition.path).exists():
            raise RuntimeError(f"wipefs: error: {partition.path}: probing initialization failed: No such file or directory")


class StepTest(unittest.TestCase):
    def load(self, steps, udev_sync=_udev_sync):
        """The adapter's wrapper, with a device handler that records its
        calls, a step timer that records its labels in steps, and udev_sync
        as archinstall's udevadm settle."""
        handler = DeviceHandler()
        # luks_tuning replaces Luks2's methods when the adapter loads; here
        # Luks2 is the stand-in the wrapper is observed on.
        self.enterContext(mock.patch.dict(os.environ, {"OMARCHY_LUKS_TUNING": "0"}))

        @contextmanager
        def time_step(label):
            try:
                yield
            finally:
                steps.append(label)

        arch = self.enterContext(adapter({
            "archinstall.lib.disk.device_handler": {"device_handler": handler, "udev_sync": udev_sync},
            "archinstall.lib.disk.filesystem": {"udev_sync": udev_sync},
            "archinstall.lib.disk.luks": {"Luks2": Luks2},
            "archinstall.lib.models.device": {"FilesystemType": FilesystemType},
        }))
        phases = types.ModuleType("orchestrator.phases_impl")
        phases._time_step = time_step
        self.enterContext(mock.patch.dict(sys.modules, {
            "orchestrator.phases_impl": phases,
            "parted": types.SimpleNamespace(Disk=Disk),
        }))
        self.enterContext(mock.patch.object(arch, "info", steps.append))
        return (arch._filesystem_step_tweaks, handler,
                sys.modules["archinstall.lib.disk.device_handler"], sys.modules["archinstall.lib.disk.filesystem"])


class FilesystemStepTweaks(StepTest):

    def run_step(self, throwaway, body=None):
        steps = []
        tweaks, handler, dh_module, fs_module = self.load(steps)
        settle_before = (dh_module.udev_sync, fs_module.udev_sync)
        luks_before = (Luks2.__dict__["encrypt"], Luks2.__dict__["unlock"])
        commit_before = Disk.__dict__["commit"]
        try:
            with tweaks(throwaway):
                handler.partition("disk")
                handler.format(FilesystemType.FAT32, Path("/dev/x1"))
                Luks2().encrypt(); Luks2().unlock()
                handler.format(FilesystemType.BTRFS, Path("/dev/mapper/root"))
                handler.create_btrfs_volumes("root")
                dh_module.udev_sync(); fs_module.udev_sync()
                if body:
                    body()
        finally:
            self.assertNotIn("format", vars(handler), "the patched format was left on the device handler")
            self.assertNotIn("partition", vars(handler))
            self.assertEqual(settle_before, (dh_module.udev_sync, fs_module.udev_sync))
            self.assertEqual(luks_before, (Luks2.__dict__["encrypt"], Luks2.__dict__["unlock"]))
            self.assertIs(commit_before, Disk.__dict__["commit"], "parted.Disk.commit was left wrapped")
        return steps, handler.calls

    def test_throwaway_btrfs_is_made_without_the_whole_device_trim(self):
        steps, calls = self.run_step(True)
        formats = [c for c in calls if c[0] == "format"]
        self.assertEqual(formats[0][3], [], "the ESP's mkfs must not change")
        self.assertEqual(formats[1][3], ["-K"])
        self.assertTrue(any("mkfs.btrfs -K" in s for s in steps))

    def test_a_filesystem_that_stays_keeps_its_trim(self):
        steps, calls = self.run_step(False)
        self.assertEqual([c[3] for c in calls if c[0] == "format"], [[], []])

    def test_every_piece_is_timed(self):
        steps, _ = self.run_step(True)
        for label in ("FS.partition", "FS.mkfs.fat32", "FS.luksFormat", "FS.luks_open", "FS.create_btrfs_subvolumes"):
            self.assertTrue(any(s.startswith(label) for s in steps), f"{label} missing from {steps}")

    def test_names_are_restored_when_the_step_raises(self):
        def boom():
            raise RuntimeError("parted lost a race")
        with self.assertRaises(RuntimeError):
            self.run_step(True, boom)


class PartitionNodesAfterCommit(StepTest):
    """udevd re-reads the table parted just wrote, dropping and adding back
    every partition; archinstall must not wipefs into that gap."""

    def setUp(self):
        self.dev = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.nodes = [self.dev / "vda1", self.dev / "vda2"]
        for node in self.nodes:
            node.touch()

    def partition(self, disk, udev_sync=_udev_sync):
        steps = []
        tweaks = self.load(steps, udev_sync)[0]
        try:
            with tweaks(False):
                archinstall_partition(disk)
        finally:
            for timer in disk.rereads:
                timer.cancel()
        return steps

    def test_wipefs_waits_for_the_nodes_the_reread_adds_back(self):
        disk = Disk(str(self.dev), self.nodes, reread=0.3)
        self.partition(disk)
        self.assertTrue(all(node.exists() for node in self.nodes))

    def test_udevadm_settle_runs_after_the_commit(self):
        disk = Disk(str(self.dev), self.nodes, reread=0.3)
        settled = []

        def settle():
            # The real settle returns once udevd's re-read is done.
            for timer in disk.rereads:
                timer.join()
            settled.append(all(node.exists() for node in self.nodes))

        self.partition(disk, settle)
        self.assertEqual(settled, [True])

    def test_nodes_that_never_appear_fail_the_step_by_name(self):
        disk = Disk(str(self.dev), self.nodes, reread=None)
        commit = Disk.__dict__["commit"]
        tweaks = self.load([])[0]
        message = f"{self.dev}/vda1, {self.dev}/vda2 did not appear within 0.2s"
        with self.assertRaisesRegex(RuntimeError, re.escape(message)):
            with mock.patch("orchestrator.archinstall_adapter.PARTITION_NODES_TIMEOUT", 0.2), tweaks(False):
                archinstall_partition(disk)
        self.assertIs(Disk.__dict__["commit"], commit, "parted.Disk.commit was left wrapped")

    def test_commit_is_restored_after_the_step(self):
        commit = Disk.__dict__["commit"]
        self.partition(Disk(str(self.dev), self.nodes, reread=0.05))
        self.assertIs(Disk.__dict__["commit"], commit)



class SettleDiskNudge(StepTest):
    """commit_wrapper nudges an EVENT_LOCKED settle stall via sysfs change
    only when the disk is unlocked, never when fast or actively locked."""

    def test_fast_settle_does_not_nudge(self):
        disk = Disk("/dev/fake0", [], reread=None)
        tweaks = self.load([])[0]
        with mock.patch("orchestrator.archinstall_adapter._nudge_if_disk_unlocked") as nudge:
            with tweaks(False):
                archinstall_partition(disk)
        nudge.assert_not_called()

    def test_stranded_settle_is_nudged_and_unblocked(self):
        disk = Disk("/dev/fake0", [], reread=None)
        unblocked = threading.Event()
        nudged = []

        def fake_nudge(path, _done=None):
            nudged.append(path)
            unblocked.set()
            return True

        def stuck_settle():
            assert unblocked.wait(timeout=1.0), "settle was never nudged"

        tweaks = self.load([], stuck_settle)[0]
        with mock.patch("orchestrator.archinstall_adapter._SETTLE_NUDGE_DELAYS", (0.01, 0.05)), \
             mock.patch("orchestrator.archinstall_adapter._nudge_if_disk_unlocked", side_effect=fake_nudge):
            with tweaks(False):
                archinstall_partition(disk)
        self.assertEqual(nudged, ["/dev/fake0"])

    def test_nudge_writes_change_when_unlocked_and_skips_when_shared_locked(self):
        import fcntl
        arch = self.enterContext(adapter())
        tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        fake_dev = tmp / "nvme0n1"
        fake_dev.write_bytes(b"")
        sys_block = tmp / "sys_block"
        (sys_block / "nvme0n1").mkdir(parents=True)
        uevent = sys_block / "nvme0n1" / "uevent"

        with mock.patch.object(arch, "_whole_disk_block_device", return_value=fake_dev), \
             mock.patch.object(arch, "_SYS_BLOCK", sys_block):
            self.assertTrue(arch._nudge_if_disk_unlocked(str(fake_dev)))
            self.assertEqual(uevent.read_text(), "change\n")

            uevent.unlink()
            holder_fd = os.open(str(fake_dev), os.O_RDONLY)
            try:
                fcntl.flock(holder_fd, fcntl.LOCK_SH)
                self.assertFalse(arch._nudge_if_disk_unlocked(str(fake_dev)))
                self.assertFalse(uevent.exists())
            finally:
                os.close(holder_fd)

            # Settle already finished -> skips write even when unlocked
            already_done = threading.Event()
            already_done.set()
            self.assertFalse(arch._nudge_if_disk_unlocked(str(fake_dev), already_done))
            self.assertFalse(uevent.exists())

    def test_skip_root_btrfs_omits_throwaway_mkfs_and_subvolumes_but_formats_esp(self):
        steps = []
        tweaks, handler, _, _ = self.load(steps)
        with tweaks(True, skip_root_btrfs=True):
            handler.partition("disk")
            handler.format(FilesystemType.FAT32, Path("/dev/vda1"))
            handler.format(FilesystemType.BTRFS, Path("/dev/mapper/root"))
            handler.create_btrfs_volumes("root_part")
        self.assertEqual(
            handler.calls,
            [("partition", "disk"), ("format", "fat32", "/dev/vda1", [])],
        )
        self.assertTrue(any("FS.mkfs.btrfs (skipped" in s for s in steps))
        self.assertTrue(any("FS.create_btrfs_subvolumes (skipped" in s for s in steps))

    def test_plan_throwaway_root_mounts_standard_luks_and_rejects_multi_btrfs(self):
        arch = self.enterContext(adapter({
            "archinstall.lib.models.device": {"FilesystemType": FilesystemType},
        }))
        tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        mapper = tmp / "root"
        mapper.write_bytes(b"")
        boot_dev = tmp / "vda1"
        boot_dev.write_bytes(b"")
        root_dev = tmp / "vda2"
        root_dev.write_bytes(b"")

        subvols = [
            types.SimpleNamespace(name=Path("@"), mountpoint=Path("/"), is_root=lambda: True),
            types.SimpleNamespace(name=Path("@home"), mountpoint=Path("/home"), is_root=lambda: False),
            types.SimpleNamespace(name=Path("@log"), mountpoint=Path("/var/log"), is_root=lambda: False),
            types.SimpleNamespace(name=Path("@pkg"), mountpoint=Path("/var/cache/pacman/pkg"), is_root=lambda: False),
        ]
        boot_part = types.SimpleNamespace(
            fs_type=FilesystemType.FAT32, mountpoint=Path("/boot"), mount_options=[],
            btrfs_subvols=[], dev_path=boot_dev, mapper_name=None,
            is_efi=lambda: True, is_swap=lambda: False, is_root=lambda: False,
        )
        root_part = types.SimpleNamespace(
            fs_type=FilesystemType.BTRFS, mountpoint=None, mount_options=["noatime", "compress=zstd:1"],
            btrfs_subvols=subvols, dev_path=root_dev, mapper_name="root",
            is_efi=lambda: False, is_swap=lambda: False, is_root=lambda: True,
        )
        enc = types.SimpleNamespace(encryption_type=types.SimpleNamespace(value="luks"), partitions=[root_part])
        disk_config = types.SimpleNamespace(
            lvm_config=None,
            disk_encryption=enc,
            device_modifications=[types.SimpleNamespace(partitions=[boot_part, root_part])],
        )
        cfg = types.SimpleNamespace(disk_config=disk_config)

        self.assertTrue(arch.has_single_throwaway_root_btrfs(cfg))
        with mock.patch.dict(os.environ, {"OMARCHY_LUKS_KEEP_OPEN": "0"}):
            self.assertFalse(arch.has_single_throwaway_root_btrfs(cfg))
        with mock.patch.dict(os.environ, {"OMARCHY_LUKS_TUNING": "0"}):
            self.assertFalse(arch.has_single_throwaway_root_btrfs(cfg))

        # Nested subvolume below /boot must sort after /boot so /boot never hides it.
        subvols.append(types.SimpleNamespace(name=Path("@/boot/dtbs"), mountpoint=Path("/boot/dtbs"), is_root=lambda: False))
        with mock.patch.object(arch, "_MAPPER_DIR", tmp):
            planned = arch.plan_throwaway_root_mounts(cfg, Path("/mnt"))
        self.assertIsNotNone(planned)
        mounts, dev = planned
        self.assertEqual(dev, str(mapper))
        targets = [m["target"] for m in mounts]
        self.assertEqual(targets[0], "/mnt")
        self.assertLess(targets.index("/mnt/boot"), targets.index("/mnt/boot/dtbs"))
        boot_mount = next(m for m in mounts if m["target"] == "/mnt/boot")
        self.assertEqual(boot_mount["fstype"], "vfat")
        self.assertIn("fmask=0177", boot_mount["options"])
        self.assertIn("dmask=0077", boot_mount["options"])
        self.assertIn("subvol=/@", mounts[0]["options"])

        # Unencrypted root, multi-encrypted layout, existing root, and DELETE partitions must fall back.
        enc_none = types.SimpleNamespace(encryption_type=types.SimpleNamespace(value="no_encryption"), partitions=[])
        self.assertFalse(arch.has_single_throwaway_root_btrfs(types.SimpleNamespace(
            disk_config=types.SimpleNamespace(
                lvm_config=None, disk_encryption=enc_none,
                device_modifications=[types.SimpleNamespace(partitions=[boot_part, root_part])],
            )
        )))
        enc_both = types.SimpleNamespace(encryption_type=types.SimpleNamespace(value="luks"), partitions=[root_part, boot_part])
        self.assertFalse(arch.has_single_throwaway_root_btrfs(types.SimpleNamespace(
            disk_config=types.SimpleNamespace(
                lvm_config=None, disk_encryption=enc_both,
                device_modifications=[types.SimpleNamespace(partitions=[boot_part, root_part])],
            )
        )))
        root_part.is_create_or_modify = lambda: False
        self.assertFalse(arch.has_single_throwaway_root_btrfs(cfg))
        root_part.is_create_or_modify = lambda: True
        boot_part.is_delete = lambda: True
        self.assertFalse(arch.has_single_throwaway_root_btrfs(cfg))
        boot_part.is_delete = lambda: False

        # A second Btrfs partition (e.g. separate /home) must fall back to archinstall.
        extra_btrfs = types.SimpleNamespace(
            fs_type=FilesystemType.BTRFS, mountpoint=Path("/srv"), mount_options=[],
            btrfs_subvols=[], dev_path=root_dev, mapper_name=None,
            is_efi=lambda: False, is_swap=lambda: False, is_root=lambda: False,
        )
        disk_config.device_modifications[0].partitions.append(extra_btrfs)
        self.assertFalse(arch.has_single_throwaway_root_btrfs(cfg))

if __name__ == "__main__":
    unittest.main()
