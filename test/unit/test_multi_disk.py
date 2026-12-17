"""Unit tests for the multi-disk Btrfs plan: layout arithmetic, pre-flight
validation, the pre-mounted crypttab/cmdline it writes, and ESP mirroring."""

from __future__ import annotations

import contextlib
import subprocess
import sys
import tempfile
import types
import unittest
from contextlib import ExitStack
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "configs/airootfs/usr/share/omarchy-iso"))
sys.path.insert(0, str(ROOT / "test/unit"))

import archinstall_fakes  # noqa: E402

with archinstall_fakes.archinstall():
    from orchestrator import free_space as fs  # noqa: E402
    from orchestrator import multi_disk as md  # noqa: E402
    from orchestrator import phases_impl  # noqa: E402

MIB = 1024 * 1024
GIB = 1024 * MIB


def good_plan(**overrides):
    plan = {
        "disks": ["/dev/vda", "/dev/vdb"],
        "raid_profile": "raid0",
        "esp_size_b": 2 * GIB,
        "encrypt": True,
        "esp_mirror": True,
    }
    plan.update(overrides)
    return plan


class MultiDiskTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.target = self.base / "mnt"
        self.target.mkdir()
        self.disks = []
        for name in ("vda", "vdb", "vdc"):
            path = self.base / "dev" / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
            self.disks.append(path)
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.stack.enter_context(mock.patch.object(md.os.path, "isdir", return_value=True))
        self.stack.enter_context(mock.patch.object(md.os.path, "ismount", return_value=False))
        self.stack.enter_context(mock.patch.object(fs, "_is_block_device", return_value=True))
        self.stack.enter_context(mock.patch.object(fs, "_block_device_size", return_value=500 * GIB))
        self.stack.enter_context(mock.patch.object(fs, "_boot_medium_disk", return_value=self.base / "dev" / "sdz"))
        self.stack.enter_context(mock.patch.object(md, "_mounted_children", return_value=[]))

    def ctx(self, plan=None, password="s3cret"):
        omarchy_install = {"multi_disk_plan": plan} if plan is not None else {}
        return types.SimpleNamespace(
            target=self.target,
            omarchy_install=omarchy_install,
            user_credentials={"encryption_password": password} if password is not None else {},
            state={},
        )


class DiskLayoutTest(unittest.TestCase):
    def test_layout_reserves_gpt_and_puts_the_esp_first(self):
        layout = md.disk_layout(500 * GIB)
        self.assertEqual(layout["efi_start_b"], 1 * MIB)
        self.assertEqual(layout["efi_end_b"], 1 * MIB + 2 * GIB)
        self.assertEqual(layout["root_start_b"] % MIB, 0)
        self.assertEqual(layout["root_start_b"], layout["efi_end_b"])
        self.assertEqual(layout["root_end_b"], 500 * GIB - 1 * MIB)

    def test_a_disk_too_small_for_esp_and_root_is_refused(self):
        with self.assertRaisesRegex(RuntimeError, "no room"):
            md.disk_layout(2 * GIB)


class PlanTest(MultiDiskTestCase):
    def test_plan_is_read_only_when_present(self):
        self.assertIsNone(md.multi_disk_plan(self.ctx()))
        plan = good_plan()
        self.assertEqual(md.multi_disk_plan(self.ctx(plan)), plan)

    def test_plan_must_be_an_object(self):
        self.assertIsNone(md.multi_disk_plan(self.ctx("raid0")))


class ValidateTest(MultiDiskTestCase):
    def plan_disks(self, *indexes):
        return [str(self.disks[i]) for i in indexes]

    def test_good_plan_resolves_every_disk(self):
        resolved = md.validate_multi_disk_plan(self.ctx(good_plan(disks=self.plan_disks(0, 1))))
        self.assertEqual(resolved, [self.disks[0].resolve(), self.disks[1].resolve()])

    def test_duplicate_disk_is_refused(self):
        with self.assertRaisesRegex(RuntimeError, "twice"):
            md.validate_multi_disk_plan(self.ctx(good_plan(disks=self.plan_disks(0, 0))))

    def test_missing_disk_is_refused(self):
        plan = good_plan(disks=[str(self.disks[0]), str(self.base / "dev" / "missing")])
        with self.assertRaisesRegex(RuntimeError, "does not exist"):
            md.validate_multi_disk_plan(self.ctx(plan))

    def test_boot_medium_is_refused(self):
        boot = self.base / "dev" / "sdz"
        boot.touch()
        with self.assertRaisesRegex(RuntimeError, "boot medium"):
            md.validate_multi_disk_plan(self.ctx(good_plan(disks=[str(self.disks[0]), str(boot)])))

    def test_raid_profile_needs_enough_disks(self):
        with self.assertRaisesRegex(RuntimeError, "at least 4"):
            md.validate_multi_disk_plan(self.ctx(good_plan(disks=self.plan_disks(0, 1), raid_profile="raid10")))

    def test_one_disk_is_not_a_multi_disk_plan(self):
        with self.assertRaisesRegex(RuntimeError, "at least two disks"):
            md.validate_multi_disk_plan(self.ctx(good_plan(disks=self.plan_disks(0))))

    def test_unknown_profile_is_refused(self):
        with self.assertRaisesRegex(RuntimeError, "raid_profile"):
            md.validate_multi_disk_plan(self.ctx(good_plan(disks=self.plan_disks(0, 1), raid_profile="raid5")))

    def test_unencrypted_plan_is_refused(self):
        with self.assertRaisesRegex(RuntimeError, "encrypted"):
            md.validate_multi_disk_plan(self.ctx(good_plan(disks=self.plan_disks(0, 1), encrypt=False)))

    def test_missing_passphrase_is_refused(self):
        with self.assertRaisesRegex(RuntimeError, "encryption_password"):
            md.validate_multi_disk_plan(self.ctx(good_plan(disks=self.plan_disks(0, 1)), password=None))

    def test_uefi_is_required(self):
        with mock.patch.object(md.os.path, "isdir", return_value=False):
            with self.assertRaisesRegex(RuntimeError, "UEFI"):
                md.validate_multi_disk_plan(self.ctx(good_plan(disks=self.plan_disks(0, 1))))

    def test_mounted_disk_is_refused(self):
        with mock.patch.object(md, "_mounted_children", return_value=["/dev/vda1 /mnt/old"]):
            with self.assertRaisesRegex(RuntimeError, "mounted partitions"):
                md.validate_multi_disk_plan(self.ctx(good_plan(disks=self.plan_disks(0, 1))))

    def test_mounted_target_is_refused(self):
        with mock.patch.object(md.os.path, "ismount", return_value=True):
            with self.assertRaisesRegex(RuntimeError, "already mounted"):
                md.validate_multi_disk_plan(self.ctx(good_plan(disks=self.plan_disks(0, 1))))

    def test_each_disk_must_be_large_enough(self):
        with mock.patch.object(fs, "_block_device_size", return_value=4 * GIB):
            with self.assertRaisesRegex(RuntimeError, "minimum"):
                md.validate_multi_disk_plan(self.ctx(good_plan(disks=self.plan_disks(0, 1))))

    def test_total_capacity_must_fit_omarchy(self):
        with mock.patch.object(fs, "_block_device_size", return_value=10 * GIB):
            with self.assertRaisesRegex(RuntimeError, "below the"):
                md.validate_multi_disk_plan(self.ctx(good_plan(disks=self.plan_disks(0, 1))))


class ExecuteTest(MultiDiskTestCase):
    def test_partitions_encrypts_and_mounts_every_disk(self):
        plan = good_plan(disks=[str(self.disks[0]), str(self.disks[1])])
        ctx = self.ctx(plan)
        ctx.state_dir = self.base / "state"
        cmds = []

        def fake_run(cmd, **kwargs):
            cmds.append(list(cmd))
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        created_seq = iter([1, 2, 1, 2])

        def fake_create(disk, _start, _end, _fstype, _name, created_parts):
            number = next(created_seq)
            created_parts.append(number)
            return number

        deferred = mock.MagicMock()
        uuids = iter(["uuid-0", "uuid-1"])

        with ExitStack() as stack:
            stack.enter_context(mock.patch.object(fs, "_create_partition", side_effect=fake_create))
            stack.enter_context(mock.patch.object(fs, "_run_disk_cmd", side_effect=lambda cmd, desc: cmds.append(list(cmd))))
            stack.enter_context(mock.patch.object(fs, "settle_disk_devices"))
            stack.enter_context(mock.patch.object(fs, "wait_for_device"))
            stack.enter_context(mock.patch.object(md, "_install_disk_numbers"))
            stack.enter_context(mock.patch.object(md, "_mkfs_esp"))
            stack.enter_context(mock.patch.object(md, "_wait_for_luks_uuid", side_effect=lambda _dev: next(uuids)))
            stack.enter_context(mock.patch.object(md, "format_and_open_luks", side_effect=[deferred, None]))
            stack.enter_context(mock.patch.object(md.subprocess, "run", side_effect=fake_run))
            stack.enter_context(mock.patch.dict(sys.modules, {"orchestrator.phases_impl": phases_impl}))
            stack.enter_context(mock.patch.object(phases_impl, "_boot_intent", return_value={"esp_mount": "/boot"}))
            md.execute_multi_disk_plan(ctx)

        vda, vdb = str(self.disks[0].resolve()), str(self.disks[1].resolve())
        created = ctx.state["multi_disk_created"]
        self.assertEqual(created["disks"], {vda: [1, 2], vdb: [1, 2]})
        self.assertEqual(created["mappers"], ["omarchy_root0", "omarchy_root1"])
        self.assertEqual(ctx.state["luks_deferred_keyslots"], [deferred])
        self.assertEqual(ctx.state["root_image_extra_devices"], ["/dev/mapper/omarchy_root1"])
        self.assertEqual(ctx.state["root_image_raid_profile"], "raid0")

        storage = ctx.omarchy_install["storage"]
        self.assertEqual(storage["root_mapper"], "/dev/mapper/omarchy_root0")
        self.assertEqual(storage["root_mappers"], ["omarchy_root0", "omarchy_root1"])
        self.assertEqual(storage["luks_uuids"], ["uuid-0", "uuid-1"])
        self.assertEqual(storage["esp_devices"], [f"{vda}1", f"{vdb}1"])
        self.assertEqual((ctx.state_dir / "root_mappers").read_text(), "omarchy_root0\nomarchy_root1\n")

        self.assertIn(["mkfs.btrfs", "-K", "-f", "-L", "OMARCHY", "/dev/mapper/omarchy_root0"], cmds)
        planned_mounts, planned_dev = ctx.state["root_image_target"]
        self.assertEqual(planned_dev, "/dev/mapper/omarchy_root0")
        self.assertEqual(
            [(Path(m["target"]).name, m["fstype"]) for m in planned_mounts],
            [("mnt", "btrfs"), ("home", "btrfs"), ("log", "btrfs"), ("pkg", "btrfs"), ("boot", "vfat")],
        )
        self.assertTrue(all(m["source"].startswith("/dev/mapper/omarchy_root0") for m in planned_mounts[:-1]))
        self.assertEqual(planned_mounts[-1]["source"], f"{vda}1")


class PrepareInstallTargetTest(MultiDiskTestCase):
    def test_multi_disk_plan_is_validated_before_the_disk_is_touched(self):
        ctx = self.ctx(good_plan(disks=[str(self.disks[0]), str(self.disks[1])]))
        order = []
        with ExitStack() as stack:
            stack.enter_context(mock.patch.object(phases_impl, "verify_install_medium",
                                                 side_effect=lambda _ctx: order.append("medium")))
            stack.enter_context(mock.patch.object(phases_impl, "validate_multi_disk_plan",
                                                 side_effect=lambda _ctx: order.append("plan")))
            stack.enter_context(mock.patch.object(phases_impl, "_release_install_disk",
                                                 side_effect=AssertionError("must not run")))
            phases_impl.prepare_install_target(ctx)
        self.assertEqual(order, ["medium", "plan"])


class PreMountedWritesTest(MultiDiskTestCase):
    def ctx_with_storage(self, **storage):
        ctx = self.ctx()
        ctx.omarchy_install["storage"] = {
            "root_mapper": "/dev/mapper/omarchy_root0",
            "root_mappers": ["omarchy_root0", "omarchy_root1"],
            "luks_uuid": "uuid-0",
            "luks_uuids": ["uuid-0", "uuid-1"],
            **storage,
        }
        return ctx

    def test_crypttab_names_every_disk(self):
        ctx = self.ctx_with_storage()
        (ctx.target / "etc").mkdir()
        phases_impl._write_pre_mounted_crypttab(ctx)
        text = (ctx.target / "etc" / "crypttab.initramfs").read_text()
        self.assertIn("omarchy_root0  UUID=uuid-0", text)
        self.assertIn("omarchy_root1  UUID=uuid-1", text)
        self.assertIn("password-cache=yes", text)

    def test_single_disk_crypttab_is_unchanged(self):
        ctx = self.ctx_with_storage(
            root_mappers=["omarchy_root"], luks_uuids=["uuid-0"], luks_uuid="uuid-0"
        )
        (ctx.target / "etc").mkdir()
        phases_impl._write_pre_mounted_crypttab(ctx)
        self.assertEqual(
            (ctx.target / "etc" / "crypttab.initramfs").read_text(),
            "omarchy_root  UUID=uuid-0  none  luks,discard,no-read-workqueue\n",
        )

    def test_cmdline_unlocks_every_luks_volume(self):
        cmdline = phases_impl._build_pre_mounted_cmdline(self.ctx_with_storage())
        tokens = cmdline.split()
        self.assertIn("rd.luks.name=uuid-0=omarchy_root0", tokens)
        self.assertIn("rd.luks.name=uuid-1=omarchy_root1", tokens)
        self.assertIn("root=/dev/mapper/omarchy_root0", tokens)
        self.assertIn("rootflags=subvol=@", tokens)
        self.assertNotIn("cryptdevice=", cmdline)

    def test_single_disk_cmdline_keeps_cryptdevice(self):
        ctx = self.ctx_with_storage(root_mappers=["omarchy_root"], luks_uuids=["uuid-0"])
        cmdline = phases_impl._build_pre_mounted_cmdline(ctx)
        self.assertIn("cryptdevice=UUID=uuid-0:omarchy_root:allow-discards,no-read-workqueue", cmdline)
        self.assertNotIn("rd.luks.name=", cmdline)


class MirrorTest(MultiDiskTestCase):
    def test_mirrors_are_synced_and_recorded(self):
        ctx = self.ctx()
        ctx.state_dir = self.base / "state"
        ctx.omarchy_install["storage"] = {
            "esp_device": "/dev/vda1",
            "esp_devices": ["/dev/vda1", "/dev/vdb1", "/dev/vdc1"],
        }
        ctx.omarchy_install["boot"] = {"esp_mount": "/boot"}
        (ctx.target / "boot").mkdir(parents=True)

        mounts, synced = [], []

        def fake_mount(source, mountpoint, **kwargs):
            mounts.append((source, Path(mountpoint)))
            Path(mountpoint).mkdir(parents=True, exist_ok=True)

        def fake_sync(source, destination):
            synced.append((Path(source), Path(destination)))

        # mirror_boot_esps imports the phase helpers at call time; the real
        # module needs archinstall, so hand it the two helpers it uses.
        fake_phases = types.ModuleType("orchestrator.phases_impl")
        fake_phases._boot_intent = lambda ctx: {"esp_mount": "/boot"}

        @contextlib.contextmanager
        def time_step(label):
            yield

        fake_phases._time_step = time_step

        with ExitStack() as stack:
            stack.enter_context(mock.patch.dict(sys.modules, {"orchestrator.phases_impl": fake_phases}))
            stack.enter_context(mock.patch.object(md, "_mount", side_effect=fake_mount))
            stack.enter_context(mock.patch.object(md, "_sync_fat_tree", side_effect=fake_sync))
            stack.enter_context(mock.patch.object(md.subprocess, "run"))
            stack.enter_context(
                mock.patch.object(
                    md,
                    "capture",
                    side_effect=lambda cmd: types.SimpleNamespace(
                        stdout={"vdb1": "bbbb", "vdc1": "cccc"}.get(Path(cmd[-1]).name, "aaaa")
                    ),
                )
            )
            md.mirror_boot_esps(ctx)

        self.assertEqual([source for source, _ in mounts], ["/dev/vdb1", "/dev/vdc1"])
        self.assertEqual([source for source, _ in synced], [ctx.target / "boot"] * 2)
        conf = (ctx.target / md.BOOT_MIRRORS_CONF).read_text()
        self.assertIn("PARTUUID=bbbb", conf)
        self.assertIn("PARTUUID=cccc", conf)
        self.assertEqual(conf.count("PARTUUID="), 2)


if __name__ == "__main__":
    unittest.main()
