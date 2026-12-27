"""Unit tests for the multi-disk Btrfs plan: layout arithmetic, pre-flight
validation, the pre-mounted crypttab/cmdline it writes, and ESP mirroring."""

from __future__ import annotations

import contextlib
import shutil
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

with archinstall_fakes.archinstall(), mock.patch("importlib.metadata.version", return_value="4.4"):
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
        real_isdir = md.os.path.isdir

        def isdir(path):
            if path == "/sys/firmware/efi":
                return True
            return real_isdir(path)

        self.stack.enter_context(mock.patch.object(md.os.path, "isdir", side_effect=isdir))
        self.stack.enter_context(mock.patch.object(md.os.path, "ismount", return_value=False))
        self.stack.enter_context(mock.patch.object(fs, "_is_block_device", return_value=True))
        self.stack.enter_context(mock.patch.object(fs, "_block_device_size", return_value=500 * GIB))
        self.stack.enter_context(mock.patch.object(fs, "_boot_medium_disk", return_value=self.base / "dev" / "sdz"))
        self.stack.enter_context(mock.patch.object(md, "_mounted_children", return_value=[]))
        self.stack.enter_context(mock.patch.object(md, "_busy_holders", return_value=[]))
        self.stack.enter_context(mock.patch.object(md, "_require_whole_disk"))
        self.stack.enter_context(mock.patch.object(md, "_require_writable"))

    def ctx(self, plan=None, password="s3cret"):
        omarchy_install = {"multi_disk_plan": plan} if plan is not None else {}
        return types.SimpleNamespace(
            target=self.target,
            omarchy_install=omarchy_install,
            user_credentials={"encryption_password": password} if password is not None else {},
            state={},
        )


class DiskSafetyHelpersTest(unittest.TestCase):
    def test_mounted_children_includes_the_disk_row(self):
        listing = types.SimpleNamespace(returncode=0, stdout="/dev/sdb /data\n", stderr="")
        with mock.patch.object(md, "capture", return_value=listing):
            self.assertEqual(md._mounted_children("/dev/sdb"), ["/dev/sdb /data"])

    def test_mounted_children_fails_closed(self):
        listing = types.SimpleNamespace(returncode=1, stdout="", stderr="denied")
        with mock.patch.object(md, "capture", return_value=listing):
            with self.assertRaisesRegex(RuntimeError, "could not read mounts"):
                md._mounted_children("/dev/sdb")

    def test_whole_disk_rejects_a_partition(self):
        listing = types.SimpleNamespace(returncode=0, stdout="part\n", stderr="")
        with mock.patch.object(md, "capture", return_value=listing):
            with self.assertRaisesRegex(RuntimeError, "not a whole disk"):
                md._require_whole_disk(Path("/dev/sdb1"))

    def test_read_only_disk_is_refused(self):
        listing = types.SimpleNamespace(returncode=0, stdout="1\n", stderr="")
        with mock.patch.object(md, "capture", return_value=listing):
            with self.assertRaisesRegex(RuntimeError, "read-only"):
                md._require_writable(Path("/dev/sdb"))

    def test_busy_holders_names_md(self):
        listing = types.SimpleNamespace(returncode=0, stdout="/dev/sdb disk\n/dev/md127 raid1\n", stderr="")
        with mock.patch.object(md, "capture", return_value=listing):
            self.assertEqual(md._busy_holders("/dev/sdb"), ["/dev/md127 (raid1)"])

    def test_esp_label_fits_fat(self):
        self.assertLessEqual(len(md._esp_label(0)), 11)
        self.assertLessEqual(len(md._esp_label(10)), 11)
        self.assertEqual(md._esp_label(10), "OMCHY_EF10")
        with self.assertRaisesRegex(RuntimeError, "at most"):
            md._esp_label(md.MAX_DISKS)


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

    def test_a_filesystem_on_the_disk_row_is_mounted(self):
        with mock.patch.object(md, "_mounted_children", return_value=[f"{self.disks[0].resolve()} /data"]):
            with self.assertRaisesRegex(RuntimeError, "mounted partitions"):
                md.validate_multi_disk_plan(self.ctx(good_plan(disks=self.plan_disks(0, 1))))

    def test_open_holders_are_refused(self):
        with mock.patch.object(md, "_busy_holders", return_value=["/dev/md127 (raid1)"]):
            with self.assertRaisesRegex(RuntimeError, "holders"):
                md.validate_multi_disk_plan(self.ctx(good_plan(disks=self.plan_disks(0, 1))))

    def test_first_mapper_must_fit_the_root_image(self):
        # 8 GiB disk, 5 GiB ESP: the first root partition is under 3 GiB.
        with mock.patch.object(fs, "_block_device_size", side_effect=[8 * GIB, 64 * GIB]), \
             mock.patch.object(md, "_required_first_mapper_bytes", return_value=4 * GIB + 16 * MIB):
            with self.assertRaisesRegex(RuntimeError, "before the other disks join"):
                md.validate_multi_disk_plan(self.ctx(good_plan(
                    disks=self.plan_disks(0, 1), esp_size_b=5 * GIB
                )))

    def test_disk_idents_reject_a_replacement(self):
        plan = good_plan(
            disks=self.plan_disks(0, 1),
            disk_idents=[
                {"wwn": "0x111", "serial": "AAAA", "size_b": 500 * GIB, "by_id": str(self.disks[0])},
                {"wwn": "0x222", "serial": "BBBB", "size_b": 500 * GIB, "by_id": str(self.disks[1])},
            ],
        )
        with mock.patch.object(md, "_disk_ident", side_effect=[
            {"wwn": "0x111", "serial": "AAAA", "size_b": 500 * GIB},
            {"wwn": "0x999", "serial": "REPL", "size_b": 500 * GIB},
        ]):
            with self.assertRaisesRegex(RuntimeError, "not the selected device"):
                md.validate_multi_disk_plan(self.ctx(plan))

    def test_too_many_disks_for_fat_labels(self):
        paths = []
        for i in range(md.MAX_DISKS + 1):
            p = self.base / "dev" / f"sd{i}"
            p.parent.mkdir(parents=True, exist_ok=True)
            p.touch()
            paths.append(str(p))
        with self.assertRaisesRegex(RuntimeError, "at most"):
            md.validate_multi_disk_plan(self.ctx(good_plan(disks=paths)))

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
        self.assertEqual(
            (ctx.state_dir / "root_luks_devices").read_text(),
            f"{vda}2\n{vdb}2\n",
        )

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
    def setUp(self):
        super().setUp()
        # These writers import luks_tuning at call time; that module needs
        # archinstall, which these tests do not load. A stand-in is enough
        # to pin the option strings and exercise crypttab_options.
        fake = types.ModuleType("orchestrator.luks_tuning")
        fake.cmdline_options = lambda *_a, **_k: "allow-discards,no-read-workqueue"
        fake.crypttab_options = lambda opts: opts.replace("allow-discards", "discard")
        self.stack.enter_context(mock.patch.dict(sys.modules, {"orchestrator.luks_tuning": fake}))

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

    def test_deferred_crypttab_uses_the_provisioning_keyfile(self):
        ctx = self.ctx_with_storage()
        ctx.defer_provisioning = True
        (ctx.target / "etc").mkdir()
        phases_impl._write_pre_mounted_crypttab(ctx)
        text = (ctx.target / "etc" / "crypttab.initramfs").read_text()
        self.assertIn("/etc/omarchy/provisioning.key", text)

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

    def test_crypttab_accepts_luks_options_kwarg(self):
        ctx = self.ctx_with_storage(
            root_mappers=["omarchy_root"], luks_uuids=["uuid-0"], luks_uuid="uuid-0"
        )
        (ctx.target / "etc").mkdir()
        phases_impl._write_pre_mounted_crypttab(
            ctx, luks_options="allow-discards,no-read-workqueue,no-write-workqueue"
        )
        self.assertIn("no-write-workqueue", (ctx.target / "etc" / "crypttab.initramfs").read_text())

    def test_cmdline_unlocks_every_luks_volume(self):
        cmdline = phases_impl._build_pre_mounted_cmdline(self.ctx_with_storage())
        tokens = cmdline.split()
        self.assertIn("rd.luks.name=uuid-0=omarchy_root0", tokens)
        self.assertIn("rd.luks.name=uuid-1=omarchy_root1", tokens)
        self.assertIn("rd.luks.options=uuid-0=discard,no-read-workqueue", tokens)
        self.assertIn("root=/dev/mapper/omarchy_root0", tokens)
        self.assertIn("rootflags=subvol=@", tokens)
        self.assertNotIn("cryptdevice=", cmdline)

    def test_mkinitcpio_hooks_switch_to_sd_encrypt(self):
        ctx = self.ctx_with_storage()
        (ctx.target / "etc").mkdir()
        phases_impl._write_multi_disk_mkinitcpio_hooks(ctx)
        text = (ctx.target / "etc/mkinitcpio.conf.d/99-omarchy-multi-disk-hooks.conf").read_text()
        self.assertIn("sd-encrypt", text)
        self.assertIn("systemd", text)
        self.assertIn("encrypt)", text)

    def test_deferred_multi_disk_cmdline_uses_rd_luks_key(self):
        ctx = self.ctx_with_storage()
        ctx.defer_provisioning = True
        cmdline = phases_impl._build_pre_mounted_cmdline(ctx)
        self.assertIn("rd.luks.key=uuid-0=/etc/omarchy/provisioning.key", cmdline)
        self.assertIn("rd.luks.key=uuid-1=/etc/omarchy/provisioning.key", cmdline)

    def test_single_disk_cmdline_keeps_cryptdevice(self):
        ctx = self.ctx_with_storage(root_mappers=["omarchy_root"], luks_uuids=["uuid-0"])
        cmdline = phases_impl._build_pre_mounted_cmdline(
            ctx, luks_options="allow-discards,no-read-workqueue"
        )
        self.assertIn("cryptdevice=UUID=uuid-0:omarchy_root:allow-discards,no-read-workqueue", cmdline)
        self.assertNotIn("rd.luks.name=", cmdline)


class MirrorTest(MultiDiskTestCase):
    def test_mirrors_are_synced_and_recorded(self):
        ctx = self.ctx(good_plan())
        ctx.state_dir = self.base / "state"
        ctx.state["multi_disk_created"] = {"disks": {"/dev/vda": [1, 2]}, "mappers": ["omarchy_root0"]}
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
            stack.enter_context(mock.patch.object(md, "install_boot_mirror_runtime"))
            stack.enter_context(mock.patch.object(md.subprocess, "run", return_value=subprocess.CompletedProcess(["umount"], 0)))
            stack.enter_context(
                mock.patch.object(
                    md,
                    "capture_identifier",
                    side_effect=lambda cmd, what: {"vdb1": "bbbb", "vdc1": "cccc"}.get(Path(cmd[-1]).name, "aaaa"),
                )
            )
            md.mirror_boot_esps(ctx)

        self.assertEqual([source for source, _ in mounts], ["/dev/vdb1", "/dev/vdc1"])
        self.assertEqual([source for source, _ in synced], [ctx.target / "boot"] * 2)
        conf = (ctx.target / md.BOOT_MIRRORS_CONF).read_text()
        self.assertIn("PARTUUID=bbbb", conf)
        self.assertIn("PARTUUID=cccc", conf)
        self.assertEqual(conf.count("PARTUUID="), 2)

    def test_mirrors_do_not_run_without_a_multi_disk_plan(self):
        ctx = self.ctx()
        ctx.state_dir = self.base / "state"
        ctx.omarchy_install["storage"] = {
            "esp_device": "/dev/nvme0n1p1",
            "esp_devices": ["/dev/nvme0n1p1", "/dev/nvme0n1p6"],
        }
        with mock.patch.object(md, "_sync_fat_tree") as sync:
            md.mirror_boot_esps(ctx)
        sync.assert_not_called()

    def test_empty_partuuid_fails_the_install(self):
        ctx = self.ctx(good_plan())
        ctx.state_dir = self.base / "state"
        ctx.state["multi_disk_created"] = {"disks": {}, "mappers": []}
        ctx.omarchy_install["storage"] = {
            "esp_device": "/dev/vda1",
            "esp_devices": ["/dev/vda1", "/dev/vdb1"],
        }
        fake_phases = types.ModuleType("orchestrator.phases_impl")
        fake_phases._boot_intent = lambda ctx: {"esp_mount": "/boot"}

        @contextlib.contextmanager
        def time_step(label):
            yield

        fake_phases._time_step = time_step
        (ctx.target / "boot").mkdir(parents=True)

        with ExitStack() as stack:
            stack.enter_context(mock.patch.dict(sys.modules, {"orchestrator.phases_impl": fake_phases}))
            stack.enter_context(mock.patch.object(md, "_mount"))
            stack.enter_context(mock.patch.object(md, "_sync_fat_tree"))
            stack.enter_context(mock.patch.object(md.subprocess, "run", return_value=subprocess.CompletedProcess(["umount"], 0)))
            stack.enter_context(mock.patch.object(md, "capture_identifier", return_value=""))
            with self.assertRaisesRegex(RuntimeError, "no PARTUUID"):
                md.mirror_boot_esps(ctx)

    def test_efi_files_are_published_atomically(self):
        src = self.base / "esp-src"
        dst = self.base / "esp-dst"
        (src / "EFI" / "Linux").mkdir(parents=True)
        (dst / "EFI" / "Linux").mkdir(parents=True)
        uki = src / "EFI" / "Linux" / "omarchy.efi"
        uki.write_bytes(b"MZ" + b"\0" * 64)
        (src / "limine.conf").write_text("timeout: 5\n")
        md._sync_fat_tree(src, dst)
        self.assertEqual((dst / "EFI" / "Linux" / "omarchy.efi").read_bytes(), uki.read_bytes())
        self.assertEqual((dst / "limine.conf").read_text(), "timeout: 5\n")
        leftovers = [p.name for p in dst.rglob("*") if ".omarchy-new" in p.name]
        self.assertEqual(leftovers, [])


class EnrollTest(unittest.TestCase):
    def test_deferred_keyslots_start_one_at_a_time(self):
        first = mock.Mock(_thread=None, _done=False)
        second = mock.Mock(_thread=None, _done=False)
        ctx = types.SimpleNamespace(state={"luks_deferred_keyslots": [first, second]})
        phases_impl._start_luks_keyslot_enroll(ctx)
        first.start.assert_called_once()
        second.start.assert_not_called()

        first._thread = mock.Mock(is_alive=mock.Mock(return_value=True))
        phases_impl._start_luks_keyslot_enroll(ctx)
        second.start.assert_not_called()

        first._thread = mock.Mock(is_alive=mock.Mock(return_value=False))
        first._done = True
        phases_impl._start_luks_keyslot_enroll(ctx)
        second.start.assert_called_once()


class RuntimeInstallTest(MultiDiskTestCase):
    def test_runtime_files_name_every_luks_volume(self):
        ctx = self.ctx()
        ctx.omarchy_install["storage"] = {"luks_uuids": ["uuid-0", "uuid-1"]}
        (ctx.target / "usr/share/omarchy/install/provisioning").mkdir(parents=True)
        (ctx.target / "usr/share/omarchy/install/provisioning/luks-rekey.sh").write_text("luks_rekey() { :; }\n")
        (ctx.target / "usr/bin").mkdir(parents=True)
        (ctx.target / "usr/bin/omarchy-drive-password").write_text("change_luks_key() { :; }\nlogin=false\n")
        (ctx.target / "usr/bin/omarchy-security-passwordless-login").write_text(
            "enable_locked() { :; }\ncase \"${1:-}\" in\nesac\n"
        )
        md.install_multi_disk_runtime(ctx)
        conf = (ctx.target / md.LUKS_VOLUMES_CONF).read_text()
        self.assertIn("UUID=uuid-0", conf)
        self.assertIn("UUID=uuid-1", conf)
        self.assertIn("luks-rekey-multi.sh", (ctx.target / "usr/share/omarchy/install/provisioning/luks-rekey.sh").read_text())
        self.assertIn("omarchy_luks_other_devices", (ctx.target / "usr/bin/omarchy-drive-password").read_text())
        self.assertIn("omarchy_luks_other_devices", (ctx.target / "usr/bin/omarchy-security-passwordless-login").read_text())


class BootMediumTest(unittest.TestCase):
    def test_unresolved_local_boot_source_fails_closed(self):
        def capture(cmd):
            if cmd[0] == "findmnt":
                return types.SimpleNamespace(returncode=0, stdout="iso9660 /dev/omarchy-missing-boot\n", stderr="")
            raise AssertionError(cmd)

        with mock.patch.object(fs, "capture", side_effect=capture):
            with self.assertRaisesRegex(RuntimeError, "cannot resolve boot medium"):
                fs._boot_medium_disk()

    def test_nfs_boot_is_not_a_local_disk(self):
        with mock.patch.object(
            fs, "capture",
            return_value=types.SimpleNamespace(returncode=0, stdout="nfs server:/export\n", stderr=""),
        ):
            self.assertIsNone(fs._boot_medium_disk())

    def test_multiple_boot_sources_fail_closed(self):
        with mock.patch.object(
            fs, "capture",
            return_value=types.SimpleNamespace(
                returncode=0, stdout="nfs server:/export\niso9660 /dev/sda2\n", stderr=""
            ),
        ):
            with self.assertRaisesRegex(RuntimeError, "multiple sources"):
                fs._boot_medium_disk()

    def test_direct_partition_walks_to_the_disk(self):
        def capture(cmd):
            if cmd[:2] == ["lsblk", "-srno"]:
                return types.SimpleNamespace(
                    returncode=0, stdout="part /dev/sda2\ndisk /dev/sda\n", stderr=""
                )
            raise AssertionError(cmd)

        def resolve(self, strict=False):
            text = str(self)
            if text in ("/dev/sda2", "/dev/sda"):
                return Path(text)
            return Path(text)

        with mock.patch.object(fs, "capture", side_effect=capture), \
             mock.patch.object(Path, "resolve", resolve):
            self.assertEqual(fs._whole_disk_of("/dev/sda2"), Path("/dev/sda"))


if __name__ == "__main__":
    unittest.main()
