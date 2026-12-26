"""Unit tests for orchestrator free-space planning, execution, LUKS deferral,
udev settling, and scoped partition rollback."""

from __future__ import annotations

import fcntl
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import types
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "configs/airootfs/usr/share/omarchy-iso"))

from orchestrator import disk_udev  # noqa: E402
from orchestrator import free_space as fs  # noqa: E402
from orchestrator import luks_calibration as luks  # noqa: E402

MIB = 1024 * 1024
GIB = 1024 * MIB


def make_ctx(tmp: Path, plan: dict | None, *, password: str = "s3cret",
             esp_mount: str = "/boot", is_protected: bool = True):
    omarchy_install = {
        "mode": "protected" if is_protected else "full_disk",
        "target_mount": str(tmp / "mnt"),
        "boot": {"esp_mount": esp_mount, "enable_fallback": True},
        "storage": {
            "esp_device": None,
            "root_device": None,
            "root_mapper": None,
            "luks_uuid": None,
            "kernel": "linux-omarchy",
        },
    }
    if plan is not None:
        omarchy_install["free_space_plan"] = plan
    creds = {"users": [{"username": "omarchy"}]}
    if password:
        creds["encryption_password"] = password
    target = tmp / "mnt"
    target.mkdir(parents=True, exist_ok=True)
    return types.SimpleNamespace(
        target=target,
        state_dir=tmp / "state",
        is_protected=is_protected,
        omarchy_install=omarchy_install,
        user_configuration={"disk_config": {"config_type": "pre_mounted_config", "mountpoint": str(target)}},
        user_credentials=creds,
        state={},
    )


SFDISK_DUAL_BOOT = """label: gpt
label-id: 11111111-2222-3333-4444-555555555555
device: /dev/nvme0n1
unit: sectors
first-lba: 34
last-lba: 2000409230
sector-size: 512

/dev/nvme0n1p1 : start=        2048, size=     4194304, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="EXIST_ESP"
/dev/nvme0n1p2 : start=     4196352, size=   419430400, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="EXISTING_DATA"
"""


class BootMediumTests(unittest.TestCase):
    def medium(self, source, devices, backing="", aliases=None, *, fstype="iso9660", status=0, error=""):
        def capture(cmd):
            if cmd == ["findmnt", "-nro", "FSTYPE,SOURCE", "--nofsroot", "--mountpoint", str(fs.BOOT_MEDIUM_MOUNT)]:
                row = f"{fstype} {source}\n" if source else ""
                return subprocess.CompletedProcess(cmd, status, stdout=row, stderr=error)
            elif cmd[:4] == ["lsblk", "-srno", "TYPE,PATH", "--"]:
                value = devices[cmd[4]]
            elif cmd == ["losetup", "--list", "--noheadings", "--raw", "--output", "BACK-MAJ:MIN", "--", "/dev/loop0"]:
                value = backing
            else:
                self.fail(f"unexpected command {cmd}")
            return subprocess.CompletedProcess(cmd, 0, stdout=value + "\n")

        def resolve(path, *, strict):
            self.assertTrue(strict)
            return Path((aliases or {}).get(str(path), path))

        with mock.patch.object(fs, "capture", capture), mock.patch.object(Path, "resolve", resolve):
            return fs._boot_medium_disk()

    def test_boot_iso_on_usb_partition(self):
        disk = self.medium("/dev/loop0", {"/dev/loop0": "loop /dev/loop0", "/dev/sda1": "part /dev/sda1\ndisk /dev/sda"},
                           "8:1", {"/dev/block/8:1": "/dev/sda1"})
        self.assertEqual(disk, Path("/dev/sda"))

    def test_device_mapper_boot_resolves_to_the_backing_disk(self):
        disk = self.medium("/dev/mapper/ventoy",
                           {"/dev/dm-0": "dm /dev/mapper/ventoy\npart /dev/sda1\ndisk /dev/sda"},
                           aliases={"/dev/mapper/ventoy": "/dev/dm-0"})
        self.assertEqual(disk, Path("/dev/sda"))

    def test_device_mapper_over_loop_resolves_to_the_backing_disk(self):
        disk = self.medium("/dev/dm-0", {"/dev/dm-0": "dm /dev/dm-0\nloop /dev/loop0", "/dev/sda": "disk /dev/sda"},
                           "8:0", {"/dev/block/8:0": "/dev/sda"})
        self.assertEqual(disk, Path("/dev/sda"))

    def test_direct_partition_and_optical(self):
        self.assertEqual(self.medium("/dev/sda1", {"/dev/sda1": "part /dev/sda1\ndisk /dev/sda"}), Path("/dev/sda"))
        self.assertEqual(self.medium("/dev/sr0", {"/dev/sr0": "rom /dev/sr0"}), Path("/dev/sr0"))

    def test_no_mount_and_pxe_have_no_local_disk(self):
        self.assertIsNone(self.medium("", {}, status=1))
        for fstype in ("nfs", "nfs4"):
            self.assertIsNone(self.medium("server:/image", {}, fstype=fstype))

    def test_unknown_source_or_ambiguous_mount_stops_validation(self):
        for fstype, source in (("vfat", "unknown"), ("nfs", "server:/image\niso9660 /dev/sda2"),
                               ("iso9660", "/dev/sda2\nnfs server:/image")):
            with self.subTest(source=source), self.assertRaisesRegex(RuntimeError, "boot medium"):
                self.medium(source, {}, fstype=fstype)

    def test_mount_lookup_error_is_not_an_absent_mount(self):
        with self.assertRaisesRegex(RuntimeError, "boot medium"):
            self.medium("", {}, status=1, error="cannot read mount table")

    def test_unresolved_block_ancestry_stops_validation(self):
        for device, backing in (("loop /dev/loop0", ""), ("loop /dev/loop0", "8:1\n8:2"),
                                ("loop /dev/loop0", "7:0"), ("part /dev/sda1", ""),
                                ("dm /dev/dm-0\ndisk /dev/sda\ndisk /dev/sdb", ""),
                                ("dm /dev/dm-0\nloop /dev/loop0\ndisk /dev/sda", "")):
            with self.subTest(device=device, backing=backing), self.assertRaisesRegex(RuntimeError, "boot medium"):
                self.medium("/dev/loop0", {"/dev/loop0": device}, backing, {"/dev/block/7:0": "/dev/loop0"})


class FreeSpaceValidationTests(unittest.TestCase):
    def setUp(self):
        # The sfdisk rows must name the same canonical disk as the validator.
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.fake_disk = self.tmp / "nvme0n1"
        self.fake_disk.write_bytes(b"")
        self.disk_size = 1000 * GIB
        self.plan = {
            "disk": str(self.fake_disk),
            "needs_mklabel": False,
            "efi_start_b": 210 * GIB,
            "efi_end_b": 212 * GIB,
            "root_start_b": 212 * GIB,
            "root_end_b": 999 * GIB,
        }
        self.sfdisk_out = SFDISK_DUAL_BOOT.replace("/dev/nvme0n1", str(self.fake_disk))
        self.enterContext(mock.patch.object(fs, "_is_block_device", return_value=True))
        self.enterContext(mock.patch.object(fs, "_block_device_size", return_value=self.disk_size))
        self.enterContext(mock.patch.object(fs, "_boot_medium_disk", return_value=None))
        self.enterContext(mock.patch.object(
            fs.subprocess, "run",
            return_value=subprocess.CompletedProcess(["sfdisk"], 0, stdout=self.sfdisk_out, stderr=""),
        ))

    def test_valid_dual_boot_plan_passes(self):
        ctx = make_ctx(self.tmp, self.plan)
        resolved = fs.validate_free_space_plan(ctx)
        self.assertEqual(resolved, self.fake_disk.resolve())

    def test_rejects_overlapping_byte_range(self):
        # p2 ends at (4196352 + 419430400) * 512 = 216,901,505,024 (~202.005 GiB)
        bad = dict(self.plan, efi_start_b=200 * GIB, efi_end_b=203 * GIB)
        ctx = make_ctx(self.tmp, bad)
        with self.assertRaisesRegex(RuntimeError, "overlaps existing partition 2"):
            fs.validate_free_space_plan(ctx)

    def test_allows_exact_adjacent_boundary_after_existing_partition(self):
        p2_end = (4196352 + 419430400) * 512
        adj = dict(self.plan, efi_start_b=p2_end, efi_end_b=p2_end + 2 * GIB, root_start_b=p2_end + 2 * GIB)
        ctx = make_ctx(self.tmp, adj)
        fs.validate_free_space_plan(ctx)

    def test_rejects_one_byte_overlap_at_boundary(self):
        p2_end = (4196352 + 419430400) * 512
        bad = dict(self.plan, efi_start_b=p2_end - 1, efi_end_b=p2_end + 2 * GIB, root_start_b=p2_end + 2 * GIB)
        ctx = make_ctx(self.tmp, bad)
        with self.assertRaisesRegex(RuntimeError, "overlaps existing partition 2"):
            fs.validate_free_space_plan(ctx)

    def test_rejects_boot_medium_disk(self):
        ctx = make_ctx(self.tmp, self.plan)
        with mock.patch.object(fs, "_boot_medium_disk", return_value=self.fake_disk.resolve()):
            with self.assertRaisesRegex(RuntimeError, "boot medium disk"):
                fs.validate_free_space_plan(ctx)

    def test_rejects_non_block_device_and_missing_disk(self):
        ctx = make_ctx(self.tmp, self.plan)
        with mock.patch.object(fs, "_is_block_device", return_value=False):
            with self.assertRaisesRegex(RuntimeError, "not a block device"):
                fs.validate_free_space_plan(ctx)
        missing = dict(self.plan, disk=str(self.tmp / "nope"))
        with self.assertRaisesRegex(RuntimeError, "does not exist"):
            fs.validate_free_space_plan(make_ctx(self.tmp, missing))

    def test_rejects_invalid_ranges_and_non_int_types(self):
        for overrides in (
            {"efi_start_b": 0},
            {"efi_end_b": 209 * GIB},
            {"root_start_b": 211 * GIB},
            {"root_end_b": self.disk_size + 1},
            {"efi_start_b": True},
            {"needs_mklabel": 0},
        ):
            bad = dict(self.plan, **overrides)
            with self.subTest(overrides=overrides), self.assertRaises(RuntimeError):
                fs.validate_free_space_plan(make_ctx(self.tmp, bad))

    def test_rejects_mounted_target(self):
        ctx = make_ctx(self.tmp, self.plan)
        with mock.patch.object(fs.os.path, "ismount", return_value=True):
            with self.assertRaisesRegex(RuntimeError, "already mounted"):
                fs.validate_free_space_plan(ctx)

    def test_rejects_mbr_with_more_than_two_partitions(self):
        mbr = (
            f"label: dos\nsector-size: 512\n"
            f"{self.fake_disk}1 : start=2048, size=204800\n"
            f"{self.fake_disk}2 : start=206848, size=204800\n"
            f"{self.fake_disk}3 : start=411648, size=204800\n"
        )
        with mock.patch.object(
            fs.subprocess, "run",
            return_value=subprocess.CompletedProcess(["sfdisk"], 0, stdout=mbr, stderr=""),
        ):
            with self.assertRaisesRegex(RuntimeError, "MBR disk .* already has 3 partitions"):
                fs.validate_free_space_plan(make_ctx(self.tmp, self.plan))

    def test_rejects_needs_mklabel_when_partitions_exist(self):
        bad = dict(self.plan, needs_mklabel=True)
        with self.assertRaisesRegex(RuntimeError, "mklabel gpt .* already exist"):
            fs.validate_free_space_plan(make_ctx(self.tmp, bad))

    def test_allows_needs_mklabel_on_unpartitioned_disk(self):
        blank = dict(self.plan, needs_mklabel=True)
        with mock.patch.object(
            fs.subprocess, "run",
            return_value=subprocess.CompletedProcess(["sfdisk"], 1, stdout="", stderr="no partition table"),
        ):
            fs.validate_free_space_plan(make_ctx(self.tmp, blank))

    def test_rejects_a_plan_without_password(self):
        ctx = make_ctx(self.tmp, self.plan, password="")
        with self.assertRaisesRegex(RuntimeError, "needs encryption_password"):
            fs.validate_free_space_plan(ctx)


class PartitionParsingAndCreationTests(unittest.TestCase):
    def test_partition_path_naming(self):
        self.assertEqual(fs.partition_path("/dev/nvme0n1", 3), "/dev/nvme0n1p3")
        self.assertEqual(fs.partition_path("/dev/mmcblk0", 4), "/dev/mmcblk0p4")
        self.assertEqual(fs.partition_path("/dev/loop0", 1), "/dev/loop0p1")
        self.assertEqual(fs.partition_path("/dev/vda", 2), "/dev/vda2")
        self.assertEqual(fs.partition_path("/dev/sda", 3), "/dev/sda3")

    def test_sfdisk_parser_handles_4kn_and_holey_gpt(self):
        dump = (
            "label: gpt\n"
            "sector-size: 4096\n"
            "/dev/nvme0n1p1 : start= 256, size= 524288, name=\"ESP\"\n"
            "/dev/nvme0n1p4 : start= 2000000, size= 1000000, name=\"DATA\"\n"
        )
        label, rows = fs._parse_sfdisk_dump("/dev/nvme0n1", dump)
        self.assertEqual(label, "gpt")
        self.assertEqual(rows, [
            (1, 256 * 4096, 524288 * 4096),
            (4, 2000000 * 4096, 1000000 * 4096),
        ])

    def test_real_parted_and_sfdisk_holey_gpt_slot_discovery_and_rollback(self):
        if shutil.which("parted") is None or shutil.which("sfdisk") is None:
            self.skipTest("parted/sfdisk unavailable")
        with tempfile.TemporaryDirectory() as tmpdir:
            img = Path(tmpdir) / "disk.img"
            with open(img, "wb") as stream:
                stream.truncate(64 * MIB)
            subprocess.run(["parted", "--script", str(img), "mklabel", "gpt"], check=True)
            subprocess.run(["parted", "--script", str(img), "mkpart", "P1", "fat32", "1MiB", "5MiB"], check=True)
            subprocess.run(["parted", "--script", str(img), "mkpart", "HOLE", "ext4", "5MiB", "25MiB"], check=True)
            subprocess.run(["parted", "--script", str(img), "mkpart", "P3", "ext4", "25MiB", "30MiB"], check=True)
            subprocess.run(["parted", "--script", str(img), "rm", "2"], check=True)

            created: list[int] = []
            # Creating inside the hole assigns slot 2 (not 4!), with exact end-1 alignment.
            n1 = fs._create_partition(str(img), 5 * MIB, 10 * MIB, "fat32", "OMARCHY_EFI", created)
            n2 = fs._create_partition(str(img), 10 * MIB, 25 * MIB, "btrfs", "OMARCHY_ROOT", created)
            self.assertEqual((n1, n2), (2, 4))
            self.assertEqual(created, [2, 4])

            ctx = types.SimpleNamespace(state={"free_space_created_parts": {"disk": str(img), "parts": created}})
            with mock.patch.object(fs, "settle_disk_devices"):
                fs.rollback_free_space_parts(ctx)
            self.assertEqual(created, [])
            _, remaining = fs._read_partition_table(str(img))
            self.assertEqual([r[0] for r in remaining], [1, 3])

    def test_create_partition_uses_primary_on_mbr(self):
        calls = []
        tables = iter([
            ("dos", [(1, MIB, 10 * MIB)]),
            ("dos", [(1, MIB, 10 * MIB), (2, 11 * MIB, 2 * GIB)]),
        ])
        def fake_run(cmd, **kwargs):
            calls.append(list(cmd))
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
        created: list[int] = []
        with mock.patch.object(fs, "_read_partition_table", side_effect=lambda _: next(tables)),                 mock.patch.object(fs.subprocess, "run", side_effect=fake_run):
            num = fs._create_partition("/dev/sda", 11 * MIB, 11 * MIB + 2 * GIB, "fat32", "OMARCHY_EFI", created)
        self.assertEqual(num, 2)
        self.assertEqual(created, [2])
        self.assertEqual(calls[0][:5], ["parted", "--script", "/dev/sda", "mkpart", "primary"])
        self.assertEqual(calls[0][7], f"{11 * MIB + 2 * GIB - 1}B")


class SettleDiskDevicesTests(unittest.TestCase):
    def test_fast_settle_exits_without_poking(self):
        calls = []

        def fake_run(cmd, **kwargs):
            calls.append(list(cmd))
            return subprocess.CompletedProcess(cmd, 0)

        with mock.patch.object(fs.subprocess, "run", side_effect=fake_run), \
             mock.patch.object(disk_udev, "nudge_if_disk_unlocked") as nudge:
            fs.settle_disk_devices("/dev/null", timeout=15)
        self.assertEqual(calls, [["udevadm", "settle", "--timeout=15"]])
        nudge.assert_not_called()

    def test_stranded_settle_pokes_when_unlocked_and_skips_when_locked(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            fake_dev = tmp / "nvme0n1"
            fake_dev.write_bytes(b"")
            sys_block = tmp / "sys_block"
            (sys_block / "nvme0n1").mkdir(parents=True)
            uevent = sys_block / "nvme0n1" / "uevent"

            holder = os.open(str(fake_dev), os.O_RDONLY)
            try:
                fcntl.flock(holder, fcntl.LOCK_SH)
                nudge_results = []
                real_nudge = disk_udev.nudge_if_disk_unlocked

                def tracked_nudge(disk_path, done=None):
                    res = real_nudge(
                        disk_path,
                        done,
                        whole_disk_fn=lambda _: fake_dev,
                        sys_block=sys_block,
                    )
                    nudge_results.append(res)
                    if len(nudge_results) == 1:
                        fcntl.flock(holder, fcntl.LOCK_UN)
                    return res

                ran_cmds = []

                def stuck_settle(cmd, **kwargs):
                    ran_cmds.append(list(cmd))
                    wait = threading.Event()
                    for _ in range(100):
                        if uevent.exists() and uevent.read_text() == "change\n":
                            return subprocess.CompletedProcess(cmd, 0)
                        wait.wait(0.01)
                    raise AssertionError("settle was never nudged")

                with mock.patch.object(disk_udev, "SETTLE_NUDGE_DELAYS", (0.01, 0.01, 0.05)), \
                     mock.patch.object(disk_udev, "nudge_if_disk_unlocked", side_effect=tracked_nudge), \
                     mock.patch.object(fs.subprocess, "run", side_effect=stuck_settle):
                    fs.settle_disk_devices(str(fake_dev))
            finally:
                os.close(holder)

            self.assertEqual(ran_cmds, [["udevadm", "settle", "--timeout=30"]])
            self.assertEqual(nudge_results, [False, True])
            self.assertEqual(uevent.read_text(), "change\n")


class InProcessLuksTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.state = self.tmp / "result.json"
        self.enterContext(mock.patch.object(luks, "VOLUME_KEY_DIR", self.tmp))
        self.enterContext(mock.patch.object(luks, "STATE", self.state))
        self.enterContext(mock.patch.object(luks, "memory_total", return_value=8 * 1024 * 1024))
        self.enterContext(mock.patch.object(luks, "memory_available", return_value=4 * 1024 * 1024))
        self.enterContext(mock.patch.object(luks, "memory_free", return_value=4 * 1024 * 1024))
        self.enterContext(mock.patch.object(luks.os, "cpu_count", return_value=4))

    def test_format_and_open_luks_deferred_returns_entry_and_keeps_vk_until_join(self):
        image = self.tmp / "part4"
        with open(image, "wb") as stream:
            stream.truncate(64 * MIB)
        ran = []
        def fake_run(cmd, **kwargs):
            ran.append((list(cmd), kwargs))
            return subprocess.CompletedProcess(cmd, 0)
        with mock.patch.object(luks, "cached_options", return_value=[
                "--pbkdf-force-iterations", "11", "--pbkdf-memory", "1048576", "--pbkdf-parallel", "4"]),                 mock.patch.object(luks, "stop_calibration") as stop,                 mock.patch.object(luks.subprocess, "run", side_effect=fake_run):
            entry = luks.format_and_open_luks(str(image), "omarchy_root", b"secret-pw")
        stop.assert_called_once_with()
        self.assertIsNotNone(entry)
        self.assertEqual(len(ran), 2)
        self.assertIn("--sector-size", ran[0][0])
        self.assertIn("4096", ran[0][0])
        self.assertEqual(ran[0][0][ran[0][0].index("--key-slot") + 1], "1")
        self.assertIn("--persistent", ran[1][0])
        self.assertIn("--allow-discards", ran[1][0])
        self.assertIn("--perf-no_read_workqueue", ran[1][0])
        self.assertNotIn("secret-pw", " ".join(ran[0][0] + ran[1][0]))
        self.assertTrue(entry.volume_key.is_file())
        self.assertTrue(entry.temp_keyfile.is_file())
        entry.abort()
        self.assertFalse(entry.volume_key.exists())
        self.assertFalse(entry.temp_keyfile.exists())

    def test_format_and_open_luks_sync_fallback_pipes_stdin_and_removes_vk(self):
        image = self.tmp / "part4"
        with open(image, "wb") as stream:
            stream.truncate(64 * MIB)
        ran = []
        def fake_run(cmd, **kwargs):
            ran.append((list(cmd), kwargs))
            return subprocess.CompletedProcess(cmd, 0)
        with mock.patch.object(luks, "can_defer_keyslot", return_value=False),                 mock.patch.object(luks, "stop_calibration") as stop,                 mock.patch.object(luks, "pretouch_for_format"),                 mock.patch.object(luks.subprocess, "run", side_effect=fake_run):
            entry = luks.format_and_open_luks(str(image), "omarchy_root", b"sync-pw")
        stop.assert_called_once_with()
        self.assertIsNone(entry)
        self.assertEqual(ran[0][1].get("input"), b"sync-pw")
        self.assertNotIn("sync-pw", " ".join(ran[0][0]))
        self.assertEqual([p for p in self.tmp.iterdir() if p.name.startswith("omarchy-volume-key-")], [])

    def test_format_and_open_luks_cleans_all_keys_on_open_failure(self):
        image = self.tmp / "part4"
        with open(image, "wb") as stream:
            stream.truncate(64 * MIB)
        def fail_on_open(cmd, **kwargs):
            if "open" in cmd:
                raise subprocess.CalledProcessError(1, cmd)
            return subprocess.CompletedProcess(cmd, 0)
        with mock.patch.object(luks, "cached_options", return_value=[
                "--pbkdf-force-iterations", "11", "--pbkdf-memory", "1048576", "--pbkdf-parallel", "4"]),                 mock.patch.object(luks, "stop_calibration"),                 mock.patch.object(luks.subprocess, "run", side_effect=fail_on_open):
            with self.assertRaises(subprocess.CalledProcessError):
                luks.format_and_open_luks(str(image), "omarchy_root", b"secret-pw")
        self.assertEqual([p for p in self.tmp.iterdir() if p.name.startswith("omarchy-volume-key-")], [])

    def test_real_cryptsetup_in_process_deferred_enroll_and_kill_slot1(self):
        if shutil.which("cryptsetup") is None:
            self.skipTest("cryptsetup unavailable")
        image = self.tmp / "luks.img"
        with open(image, "wb") as stream:
            stream.truncate(32 * MIB)
        real_run = subprocess.run
        def run_without_dm_open(cmd, **kwargs):
            if len(cmd) >= 2 and cmd[0] == "cryptsetup" and cmd[1] == "open":
                return subprocess.CompletedProcess(cmd, 0)
            return real_run(cmd, **kwargs)
        with mock.patch.object(luks, "cached_options", return_value=[
                "--pbkdf-force-iterations", "4", "--pbkdf-memory", "65536", "--pbkdf-parallel", "1"]),                 mock.patch.object(luks, "stop_calibration"),                 mock.patch.object(luks.subprocess, "run", side_effect=run_without_dm_open):
            entry = luks.format_and_open_luks(str(image), "omarchy_root", b"real-pass")
        self.assertIsNotNone(entry)
        entry.start()
        entry.join()
        self.assertFalse(entry.volume_key.exists())
        self.assertFalse(entry.temp_keyfile.exists())
        dump = subprocess.run(["cryptsetup", "luksDump", str(image)],
                              check=True, capture_output=True, text=True).stdout
        self.assertIn("0: luks2", dump)
        self.assertIn("PBKDF:      argon2id", dump)
        self.assertIn("sector: 4096 [bytes]", dump)
        self.assertNotIn("1: luks2", dump)
        verify = subprocess.run(
            ["cryptsetup", "open", "--test-passphrase", "--key-slot", "0", str(image)],
            input=b"real-pass", capture_output=True,
        )
        self.assertEqual(verify.returncode, 0, verify.stderr.decode(errors="replace"))


class PhasesIntegrationTests(unittest.TestCase):
    def _load_phases(self):
        import importlib
        if "orchestrator.phases_impl" in sys.modules:
            return sys.modules["orchestrator.phases_impl"]
        fake_adapter = types.ModuleType("orchestrator.archinstall_adapter")
        sys.modules.setdefault("orchestrator.archinstall_adapter", fake_adapter)
        return importlib.import_module("orchestrator.phases_impl")

    def test_prepare_install_target_verifies_medium_and_validates_plan_before_touching_disk(self):
        phases = self._load_phases()
        with tempfile.TemporaryDirectory() as tmpdir:
            ctx = make_ctx(Path(tmpdir), {"disk": "/dev/nvme0n1", "needs_mklabel": False,
                                          "efi_start_b": 1, "efi_end_b": 2,
                                          "root_start_b": 2, "root_end_b": 3})
            order = []
            with mock.patch.object(phases, "verify_install_medium", side_effect=lambda _: order.append("medium")),                     mock.patch.object(phases, "validate_free_space_plan", side_effect=lambda _: order.append("plan")),                     mock.patch.object(phases, "verify_protected_mounts", side_effect=AssertionError("must not run")):
                phases.prepare_install_target(ctx)
            self.assertEqual(order, ["medium", "plan"])

    def test_prepare_install_target_preserves_caller_pre_mounted_config(self):
        phases = self._load_phases()
        with tempfile.TemporaryDirectory() as tmpdir:
            ctx = make_ctx(Path(tmpdir), None)
            ctx.omarchy_install["storage"]["luks_uuid"] = "dead-beef"
            order = []
            with mock.patch.object(phases, "verify_protected_mounts", side_effect=lambda _: order.append("mounts")),                     mock.patch.object(phases, "_root_image_target_mounts", return_value=([], "/dev/mapper/omarchy_root")),                     mock.patch.object(phases, "verify_pre_mounted_root_empty", side_effect=lambda *_: order.append("empty")),                     mock.patch.object(phases, "verify_install_medium", side_effect=lambda _: order.append("medium")):
                phases.prepare_install_target(ctx)
            self.assertEqual(order, ["mounts", "empty", "medium"])

    def test_cleanup_protected_state_rolls_back_only_created_parts(self):
        phases = self._load_phases()
        with tempfile.TemporaryDirectory() as tmpdir:
            # Orchestrator-driven free-space failure -> rolls back created parts.
            ctx = make_ctx(Path(tmpdir), {"disk": "/dev/nvme0n1"})
            ctx.state["free_space_created_parts"] = {"disk": "/dev/nvme0n1", "parts": [3, 4]}
            with mock.patch.object(phases.subprocess, "run",
                                   return_value=subprocess.CompletedProcess([], 0, stdout="", stderr="")),                     mock.patch.object(fs.subprocess, "run",
                                      return_value=subprocess.CompletedProcess([], 0, stdout="", stderr="")) as fs_run,                     mock.patch.object(fs, "settle_disk_devices") as settle:
                phases.cleanup_protected_state(ctx)
            rm_calls = [c.args[0] for c in fs_run.call_args_list if c.args[0][:3] == ["parted", "--script", "/dev/nvme0n1"]]
            self.assertEqual(rm_calls, [
                ["parted", "--script", "/dev/nvme0n1", "rm", "4"],
                ["parted", "--script", "/dev/nvme0n1", "rm", "3"],
            ])
            settle.assert_called_once_with("/dev/nvme0n1")
            self.assertEqual(ctx.state["free_space_created_parts"]["parts"], [])

            # Caller-supplied pre_mounted_config -> NEVER calls parted rm.
            caller_ctx = make_ctx(Path(tmpdir), None)
            with mock.patch.object(phases.subprocess, "run",
                                   return_value=subprocess.CompletedProcess([], 0, stdout="", stderr="")),                     mock.patch.object(fs.subprocess, "run") as fs_run2:
                phases.cleanup_protected_state(caller_ctx)
            parted_calls = [c for c in fs_run2.call_args_list if c.args and c.args[0][0] == "parted"]
            self.assertEqual(parted_calls, [])

    def test_execute_free_space_plan_runs_expected_commands_and_populates_storage(self):
        phases = self._load_phases()
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            fake_disk = tmp / "nvme0n1"
            fake_disk.write_bytes(b"")
            plan = {
                "disk": str(fake_disk),
                "needs_mklabel": False,
                "efi_start_b": 210 * GIB,
                "efi_end_b": 212 * GIB,
                "root_start_b": 212 * GIB,
                "root_end_b": 999 * GIB,
            }
            ctx = make_ctx(tmp, plan, esp_mount="/boot")
            cmds = []
            def fake_run(cmd, **kwargs):
                cmds.append(list(cmd))
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            fake_deferred = mock.MagicMock()
            created_seq = iter([3, 4])
            def fake_create(disk, start_b, end_b, fstype, name, created_parts):
                n = next(created_seq)
                created_parts.append(n)
                return n

            with mock.patch.object(fs, "validate_free_space_plan", return_value=fake_disk.resolve()),                     mock.patch.object(fs, "_create_partition", side_effect=fake_create),                     mock.patch.object(fs, "_is_block_device", return_value=True),                     mock.patch.object(fs, "settle_disk_devices"),                     mock.patch.object(fs, "wait_for_device"),                     mock.patch.object(fs, "format_and_open_luks", return_value=fake_deferred),                     mock.patch.object(fs, "capture", return_value=subprocess.CompletedProcess(
                        [], 0, stdout="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\n", stderr="")),                     mock.patch.object(fs.subprocess, "run", side_effect=fake_run),                     mock.patch.object(phases, "verify_protected_mounts") as v_mounts,                     mock.patch.object(phases, "verify_pre_mounted_root_empty") as v_empty:
                fs.execute_free_space_plan(ctx)

            efi_dev = f"{fake_disk.resolve()}p3"
            root_dev = f"{fake_disk.resolve()}p4"
            self.assertEqual(ctx.state["free_space_created_parts"], {"disk": str(fake_disk.resolve()), "parts": [3, 4]})
            self.assertEqual(ctx.state["free_space_efi_part"], 3)
            self.assertEqual(ctx.state["luks_deferred_keyslots"], [fake_deferred])
            self.assertEqual(ctx.omarchy_install["storage"]["esp_device"], efi_dev)
            self.assertEqual(ctx.omarchy_install["storage"]["root_device"], root_dev)
            self.assertEqual(ctx.omarchy_install["storage"]["root_mapper"], "/dev/mapper/omarchy_root")
            self.assertEqual(ctx.omarchy_install["storage"]["luks_uuid"], "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
            self.assertFalse(any(c and c[0] == "mkfs.btrfs" for c in cmds), f"unexpected throwaway mkfs.btrfs: {cmds}")
            self.assertFalse(any(c[:3] == ["btrfs", "subvolume", "create"] for c in cmds))
            self.assertIn(["mkfs.fat", "-F32", "-n", "OMARCHY_EFI", efi_dev], cmds)
            self.assertIn(["wipefs", "-af", efi_dev], cmds)
            self.assertIn(["wipefs", "-af", root_dev], cmds)
            planned_mounts, planned_dev = ctx.state["root_image_target"]
            self.assertEqual(planned_dev, "/dev/mapper/omarchy_root")
            self.assertEqual(
                [(m["target"], m["fstype"]) for m in planned_mounts],
                [
                    (str(ctx.target), "btrfs"),
                    (str(ctx.target / "home"), "btrfs"),
                    (str(ctx.target / "var/log"), "btrfs"),
                    (str(ctx.target / "var/cache/pacman/pkg"), "btrfs"),
                    (str(ctx.target / "boot"), "vfat"),
                ],
            )
            v_mounts.assert_not_called()
            v_empty.assert_not_called()



class DiskCmdErrorAndKeyCleanupTest(unittest.TestCase):
    def test_run_disk_cmd_logs_and_raises_stderr_detail(self):
        logged = []
        failed = subprocess.CompletedProcess(
            ["mkfs.btrfs", "-K"], 1, stdout="", stderr="ERROR: device is too small\n"
        )
        with mock.patch.object(fs.subprocess, "run", return_value=failed), \
                mock.patch.object(fs, "info", side_effect=logged.append):
            with self.assertRaises(RuntimeError) as cm:
                fs._run_disk_cmd(["mkfs.btrfs", "-K"], "creating Btrfs on /dev/nvme0n1p4")
        self.assertIn("device is too small", str(cm.exception))
        self.assertTrue(any("device is too small" in line for line in logged))

    def test_format_and_open_luks_unlinks_temp_keyfile_on_interrupt_in_deferred_cmd(self):
        with tempfile.TemporaryDirectory() as td:
            vk = Path(td) / "vk"
            tk = Path(td) / "tk"
            vk.write_bytes(b"v" * 64)
            tk.write_bytes(b"t" * 64)
            keys = iter([vk, tk])
            with mock.patch.object(luks, "can_defer_keyslot", return_value=True), \
                    mock.patch.object(luks, "stop_calibration"), \
                    mock.patch.object(luks, "new_volume_key", side_effect=lambda *a, **k: next(keys)), \
                    mock.patch.object(luks, "deferred_format_command", side_effect=KeyboardInterrupt):
                with self.assertRaises(KeyboardInterrupt):
                    luks.format_and_open_luks("/dev/nvme0n1p4", "omarchy_root", b"secret")
            self.assertFalse(vk.exists())
            self.assertFalse(tk.exists())


class FakeDisk:
    """A GPT disk as the commands boot_beside_windows runs see it: partitions
    with their type, filesystem and GUID, what sfdisk writes, what udev then
    reports, and every command run, in order. Mounts are recorded; the
    mounted ESP's files are a real directory, target/efi."""

    WINDOWS, DATA, OWN = "/dev/nvme0n1p1", "/dev/nvme0n1p3", "/dev/nvme0n1p5"

    def __init__(self, disk: str):
        self.disk = disk
        self.parts = {
            1: {"NAME": self.WINDOWS, "PARTTYPE": fs.ESP_TYPE, "FSTYPE": "vfat", "PARTUUID": "aaaa-1", "start": 1, "size": 100},
            3: {"NAME": self.DATA, "PARTTYPE": "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7", "FSTYPE": "ntfs", "PARTUUID": "aaaa-3", "start": 200, "size": 900},
            5: {"NAME": self.OWN, "PARTTYPE": fs.ESP_TYPE, "FSTYPE": "vfat", "PARTUUID": "aaaa-5", "start": 1100, "size": 2048},
        }
        self.label = "gpt"
        self.commands: list[list[str]] = []
        self.mounted: dict[str, str] = {}
        self.fail_set: set[str] = set()   # types sfdisk refuses to set
        self.ignore_set: set[str] = set()  # types sfdisk "sets" without effect
        self.stale_udev = False

    def by_name(self, name):
        return next(p for p in self.parts.values() if p["NAME"] == name)

    def table(self, _disk):
        return self.label, [(n, p["start"], p["size"]) for n, p in self.parts.items()]

    def capture(self, cmd, **_kwargs):
        cmd = list(cmd)
        self.commands.append(cmd)
        out = ""
        if cmd[:3] == ["lsblk", "-npP", "-o"]:
            out = "".join(f'NAME="{p["NAME"]}" TYPE="part" PARTTYPE="{p["PARTTYPE"]}" FSTYPE="{p["FSTYPE"]}" PARTUUID="{p["PARTUUID"]}"\n'
                          for p in self.parts.values())
        elif cmd[:2] == ["sfdisk", "--part-type"] and len(cmd) == 4:
            out = self.parts[int(cmd[3])]["PARTTYPE"].upper()
        elif cmd[:2] == ["lsblk", "-dno"]:
            part = self.by_name(cmd[3])
            out = (part["udev"] if self.stale_udev and "udev" in part else part[cmd[2]]) if cmd[2] != "PARTUUID" else part["PARTUUID"]
        elif cmd[:2] == ["findmnt", "-no"]:
            out = self.mounted.get(cmd[3], "")
        return subprocess.CompletedProcess(cmd, 0, stdout=out + "\n", stderr="")

    def run(self, cmd, **_kwargs):
        cmd = list(cmd)
        self.commands.append(cmd)
        rc = 0
        if cmd[0] == "sfdisk" and "--part-type" in cmd:
            part, parttype = self.parts[int(cmd[-2])], cmd[-1]
            if parttype in self.fail_set:
                rc = 1
            elif parttype not in self.ignore_set:
                part.setdefault("udev", part["PARTTYPE"])
                part["PARTTYPE"] = parttype
        elif cmd[0] == "udevadm":
            for part in self.parts.values():
                if not self.stale_udev:
                    part.pop("udev", None)
        elif cmd[0] == "mount" and "remount" not in " ".join(cmd):
            self.mounted[cmd[-1]] = cmd[-2]
        elif cmd[0] == "umount":
            self.mounted.pop(cmd[-1], None)
        return subprocess.CompletedProcess(cmd, rc, stdout="", stderr="")


class BootBesideWindowsTests(unittest.TestCase):
    """A free-space install beside Windows boots systemd-boot from the ESP
    Windows Boot Manager's boot entry names: the partition it made becomes an
    XBOOTLDR partition, unmounted while it changes and checked after, Windows'
    ESP is looked at read-only, and anything uncertain keeps today's layout. A
    failed install takes back off that ESP exactly what wasn't there."""

    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        disk = self.tmp / "nvme0n1"
        disk.write_bytes(b"")
        self.ctx = make_ctx(self.tmp, {"disk": str(disk)})
        self.world = FakeDisk(str(disk.resolve()))
        self.ctx.omarchy_install["storage"]["esp_device"] = FakeDisk.OWN
        self.ctx.state["free_space_efi_part"] = 5
        self.esp = self.ctx.target / "efi"
        self.boot = self.ctx.target / "boot"
        (self.esp / "EFI/Microsoft/Boot").mkdir(parents=True)
        (self.esp / "EFI/Microsoft/Boot/bootmgfw.efi").write_text("windows")
        (self.esp / "EFI/Boot").mkdir()
        (self.esp / "EFI/Boot/bootx64.efi").write_text("fallback")
        self.free = 300 * MIB
        self.enterContext(mock.patch.object(fs, "capture", side_effect=self.world.capture))
        self.enterContext(mock.patch.object(fs.subprocess, "run", side_effect=self.world.run))
        self.enterContext(mock.patch.object(fs, "_read_partition_table", side_effect=self.world.table))
        self.settled = subprocess.CompletedProcess([], 0)
        self.enterContext(mock.patch.object(fs, "settle_disk_devices", side_effect=lambda _disk: self.settled))
        self.enterContext(mock.patch.object(fs.os, "statvfs", side_effect=lambda _: types.SimpleNamespace(f_bavail=self.free, f_frsize=1)))

    def beside(self, guids=frozenset({"aaaa-1"})):
        return fs.boot_beside_windows(self.ctx, set(guids))

    def index(self, prefix):
        return next(i for i, c in enumerate(self.world.commands) if c[:len(prefix)] == prefix)

    def test_the_new_partition_becomes_xbootldr_beside_the_esp_windows_boots_from(self):
        self.assertEqual(self.beside(), FakeDisk.WINDOWS)
        commands = self.world.commands
        self.assertIn(["mount", "-t", "vfat", "-o", "ro", FakeDisk.WINDOWS, str(self.esp)], commands)
        self.assertFalse(any(c[0] == "mount" and "rw" in " ".join(c) for c in commands), "Windows' ESP stays read-only")
        self.assertLess(self.index(["umount", str(self.boot)]),
                        self.index(["sfdisk", "--no-reread", "--no-tell-kernel", "--part-type", self.world.disk, "5", fs.XBOOTLDR_TYPE]))
        self.assertLess(self.index(["udevadm", "trigger", "--action=change", FakeDisk.OWN]),
                        self.index(["mount", "-t", "vfat", FakeDisk.OWN, str(self.boot)]))
        self.assertEqual(self.world.parts[5]["PARTTYPE"], fs.XBOOTLDR_TYPE)
        boot, storage = self.ctx.omarchy_install["boot"], self.ctx.omarchy_install["storage"]
        self.assertEqual((boot["esp_mount"], boot["xbootldr_mount"], boot["enable_fallback"]), ("/efi", "/boot", False))
        self.assertEqual((storage["esp_device"], storage["xbootldr_device"]), (FakeDisk.WINDOWS, FakeDisk.OWN))
        saved = self.ctx.state["windows_esp_mount"]
        self.assertEqual(saved, {"device": FakeDisk.WINDOWS, "partuuid": "aaaa-1", "mount": str(self.esp)})

    def assert_declined(self, why):
        self.assertIsNone(why())
        self.assertEqual(self.world.parts[5]["PARTTYPE"], fs.ESP_TYPE)
        self.assertFalse(any(c[0] == "sfdisk" and "--no-reread" in c for c in self.world.commands))
        self.assertEqual(self.ctx.omarchy_install["boot"]["esp_mount"], "/boot")
        self.assertEqual(self.ctx.omarchy_install["storage"]["esp_device"], FakeDisk.OWN)
        self.assertNotIn(str(self.esp), self.world.mounted)
        self.assertNotIn("windows_esp", self.ctx.state)

    def test_anything_uncertain_keeps_an_esp_of_its_own(self):
        cases = {
            "no Windows Boot Manager entry": lambda: self.beside(set()),
            "an entry naming no ESP on this disk": lambda: self.beside({"ffff-9"}),
            "an entry naming the data partition": lambda: self.beside({"aaaa-3"}),
            "two ESPs Windows Boot Manager names": lambda: (
                self.world.parts.__setitem__(2, {"NAME": "/dev/nvme0n1p2", "PARTTYPE": fs.ESP_TYPE, "FSTYPE": "vfat",
                                                 "PARTUUID": "aaaa-2", "start": 150, "size": 40}),
                self.beside({"aaaa-1", "aaaa-2"}))[1],
            "an XBOOTLDR partition already on the disk": lambda: (
                self.world.parts[3].__setitem__("PARTTYPE", fs.XBOOTLDR_TYPE), self.beside())[1],
            "an MBR disk": lambda: (setattr(self.world, "label", "dos"), self.beside())[1],
            "another systemd-boot on Windows' ESP": lambda: ((self.esp / "EFI/systemd").mkdir(), self.beside())[1],
            "a loader.conf on Windows' ESP": lambda: (self.write_esp("loader/loader.conf", "timeout 0\n"), self.beside())[1],
            "Windows' ESP too full": lambda: (setattr(self, "free", 512 * 1024), self.beside())[1],
            "no boot manager on that ESP": lambda: ((self.esp / "EFI/Microsoft/Boot/bootmgfw.efi").unlink(), self.beside())[1],
        }
        for label, case in cases.items():
            with self.subTest(label):
                self.setUp()
                self.assert_declined(case)

    def test_a_type_that_doesnt_take_comes_back_as_esp_and_keeps_the_layout(self):
        for label, setup in {
            "sfdisk refuses": lambda: self.world.fail_set.add(fs.XBOOTLDR_TYPE),
            "the type doesn't read back": lambda: self.world.ignore_set.add(fs.XBOOTLDR_TYPE),
            "udev still reports the old type": lambda: setattr(self.world, "stale_udev", True),
        }.items():
            with self.subTest(label):
                self.setUp()
                setup()
                self.assertIsNone(self.beside())
                self.assertEqual(self.world.parts[5]["PARTTYPE"], fs.ESP_TYPE)
                self.assertEqual(self.ctx.omarchy_install["boot"]["esp_mount"], "/boot")
                self.assertNotIn("windows_esp", self.ctx.state)
                self.assertEqual(self.world.mounted.get(str(self.boot)), FakeDisk.OWN)
                self.assertNotIn(str(self.esp), self.world.mounted)

    def test_an_esp_type_that_wont_come_back_stops_the_install(self):
        self.world.ignore_set.add(fs.XBOOTLDR_TYPE)
        self.world.fail_set.add(fs.ESP_TYPE)
        self.world.parts[5]["PARTTYPE"] = "0fc63daf-8483-4772-8e79-3d69d8477de4"
        with self.assertRaisesRegex(RuntimeError, "EFI type would not come back"):
            self.beside()

    def test_udev_has_to_settle_for_a_type_to_count(self):
        # Once: the XBOOTLDR type doesn't count, and the EFI type comes back.
        results = iter([subprocess.CompletedProcess([], 1), subprocess.CompletedProcess([], 0)])
        with mock.patch.object(fs, "settle_disk_devices", side_effect=lambda _disk: next(results)):
            self.assertIsNone(self.beside())
        self.assertEqual(self.world.parts[5]["PARTTYPE"], fs.ESP_TYPE)
        self.assertEqual(self.ctx.omarchy_install["boot"]["esp_mount"], "/boot")
        # Never: the EFI type can't be confirmed either, and the install stops.
        self.setUp()
        self.settled = subprocess.CompletedProcess([], 1)
        with self.assertRaisesRegex(RuntimeError, "EFI type would not come back"):
            self.beside()

    def publish(self, before=None, during=None):
        """What finalize_systemd_boot does around omarchy-boot-switch install,
        with `before` and `during` writing other things on the ESP."""
        self.beside()
        self.world.mounted[str(self.esp)] = FakeDisk.WINDOWS
        (before or (lambda: None))()
        fs.start_windows_esp_publication(self.ctx)
        (self.esp / "EFI/systemd").mkdir(exist_ok=True)
        (self.esp / "EFI/systemd/systemd-bootx64.efi").write_text("ours")
        (during or (lambda: None))()
        (self.esp / "loader").mkdir(exist_ok=True)
        (self.esp / "loader/loader.conf").write_text("timeout 0\n")

    def write_esp(self, rel, text="not ours"):
        (self.esp / rel).parent.mkdir(parents=True, exist_ok=True)
        (self.esp / rel).write_text(text)

    def esp_files(self):
        return sorted(p.relative_to(self.esp).as_posix() for p in self.esp.rglob("*") if p.is_file())

    def restore(self):
        logged = []
        with mock.patch.object(fs, "info", side_effect=logged.append):
            fs.restore_windows_esp(self.ctx)
        return logged

    WINDOWS_FILES = ["EFI/Boot/bootx64.efi", "EFI/Microsoft/Boot/bootmgfw.efi"]

    def test_publication_checks_the_partition_before_mounting_it_writable(self):
        self.beside()
        self.world.mounted[str(self.esp)] = FakeDisk.OWN
        with self.assertRaisesRegex(RuntimeError, "isn't Windows' ESP"):
            fs.start_windows_esp_publication(self.ctx)
        self.assertFalse(any("remount,rw" in " ".join(c) for c in self.world.commands))
        self.assertNotIn("windows_esp_written", self.ctx.state)

    def test_publication_never_writes_over_a_dir_that_appeared_where_it_writes(self):
        for rel in ("EFI/systemd/other.efi", "loader/loader.conf"):
            with self.subTest(rel=rel):
                self.setUp()
                with self.assertRaisesRegex(RuntimeError, "won't write over it"):
                    self.publish(before=lambda: self.write_esp(rel, "someone else's"))
                self.assertFalse(any("remount,rw" in " ".join(c) for c in self.world.commands))
                self.assertNotIn("windows_esp_written", self.ctx.state)

    def test_a_failure_before_publication_touches_nothing(self):
        self.beside()
        self.world.mounted[str(self.esp)] = FakeDisk.WINDOWS
        self.write_esp("EFI/systemd/other.efi")
        fs.restore_windows_esp(self.ctx)
        self.assertTrue((self.esp / "EFI/systemd/other.efi").exists())
        self.assertFalse(any("remount,rw" in " ".join(c) for c in self.world.commands))

    def test_a_clean_rollback_removes_only_our_dirs_including_staging_leftovers(self):
        self.publish(during=lambda: (
            self.write_esp("loader/loader.conf.Ab12Cd", "staged"),
            self.write_esp("EFI/systemd/systemd-bootx64.efi.new", "staged"),
            self.write_esp("EFI/OEM/capsule.bin", "oem"),
        ))
        self.restore()
        self.assertEqual(self.esp_files(), sorted(self.WINDOWS_FILES + ["EFI/OEM/capsule.bin"]))
        self.assertFalse((self.esp / "EFI/systemd").exists())
        self.assertFalse((self.esp / "loader").exists())
        self.assertIn(["sync", "-f", str(self.esp)], self.world.commands)
        self.assertNotIn("windows_esp_written", self.ctx.state)

    def test_a_mid_publication_failure_still_cleans_up_for_retry(self):
        self.beside()
        self.world.mounted[str(self.esp)] = FakeDisk.WINDOWS
        fs.start_windows_esp_publication(self.ctx)
        self.write_esp("EFI/systemd/systemd-bootx64.efi", "ours")
        self.write_esp("loader/loader.conf", "timeout 0\n")
        self.restore()
        self.assertEqual(self.esp_files(), self.WINDOWS_FILES)
        self.assertFalse((self.esp / "EFI/systemd").exists())
        self.assertFalse((self.esp / "loader").exists())
        self.assertNotIn("windows_esp_written", self.ctx.state)

    def test_a_lone_random_seed_in_loader_is_accepted_and_preserved_on_rollback(self):
        self.write_esp("loader/random-seed", "seed")
        self.publish()
        self.restore()
        self.assertEqual(self.esp_files(), sorted(self.WINDOWS_FILES + ["loader/random-seed"]))
        self.assertFalse((self.esp / "EFI/systemd").exists())
        self.assertFalse((self.esp / "loader/loader.conf").exists())

    def test_a_restore_that_isnt_sure_of_the_partition_touches_nothing(self):
        self.publish()
        self.world.mounted[str(self.esp)] = FakeDisk.OWN
        logged = self.restore()
        self.assertTrue((self.esp / "loader/loader.conf").exists())
        self.assertTrue(self.ctx.state.get("windows_esp_written"))
        self.assertTrue(any("isn't Windows' ESP" in line for line in logged), logged)


if __name__ == "__main__":
    unittest.main()
