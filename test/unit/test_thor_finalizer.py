#!/usr/bin/python

"""The Thor system finalizer runs the port's apply-system helper and fails
early when a Thor target lacks it, or the PSEQ RTC blacklist it ships from
0.1.0-22, instead of falling back to the upstream one; the image's package is
checked before the disk is touched."""

import io
import sys
import tarfile
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "configs/airootfs/usr/share/omarchy-iso"))
sys.modules.setdefault("orchestrator.archinstall_adapter", types.ModuleType("orchestrator.archinstall_adapter"))

from orchestrator import phases_impl  # noqa: E402

RTC_FILES = ("etc/modprobe.d/99-raytone-thor-rtc.conf", "etc/cmdline.d/99-raytone-thor-rtc.conf")
HELPER = "usr/bin/raytone-omarchy-apply-system"


class ThorFinalizerTest(unittest.TestCase):
    def make_target(self, helper, rtc=RTC_FILES):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        target = Path(tmp.name)
        if helper:
            path = target / "usr/bin/raytone-omarchy-apply-system"
            path.parent.mkdir(parents=True)
            path.write_text("#!/bin/sh\n")
        for name in rtc:
            path = target / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("module_blacklist=nvvrs-pseq-rtc,nvvrs_pseq_rtc\n")
        return target

    def run_finalizer(self, platform, helper, defer=False, rtc=RTC_FILES):
        ctx = types.SimpleNamespace(
            target=self.make_target(helper, rtc=rtc), username="raytone", defer_provisioning=defer
        )
        commands = []
        with mock.patch.object(phases_impl, "hw_platform", return_value=platform), \
             mock.patch.object(phases_impl, "_runtime_populates_target_keyring", return_value=False), \
             mock.patch.object(phases_impl, "_target_deferred_boot_hooks", return_value=()), \
             mock.patch.object(phases_impl, "_mask_mkinitcpio_pacman_hooks"), \
             mock.patch.object(phases_impl, "_unmask_mkinitcpio_pacman_hooks"), \
             mock.patch.object(phases_impl, "_run_target_setup_command", side_effect=lambda _ctx, cmd: commands.append(cmd)), \
             mock.patch.object(phases_impl, "_prune_xpadneo_for_other_kernels"):
            phases_impl.run_system_finalizer(ctx)
        return commands

    def test_thor_target_runs_the_port_helper(self):
        for defer in (False, True):
            with self.subTest(defer=defer):
                commands = self.run_finalizer("aarch64-thor", helper=True, defer=defer)
                self.assertEqual(len(commands), 1)
                self.assertEqual(commands[0][0], "/usr/bin/raytone-omarchy-apply-system")
                self.assertEqual("--defer-provisioning" in commands[0], defer)
                self.assertEqual("--install-user" in commands[0], not defer)

    def test_thor_target_without_the_helper_fails_before_anything_else(self):
        ctx = types.SimpleNamespace(target=self.make_target(False), username="raytone", defer_provisioning=False)
        with mock.patch.object(phases_impl, "hw_platform", return_value="aarch64-thor"), \
             mock.patch.object(phases_impl, "_runtime_populates_target_keyring") as keyring, \
             mock.patch.object(phases_impl, "_mask_mkinitcpio_pacman_hooks") as mask, \
             mock.patch.object(phases_impl, "_run_target_setup_command") as run, \
             self.assertRaisesRegex(RuntimeError, "raytone-omarchy-apply-system"):
            phases_impl.run_system_finalizer(ctx)
        run.assert_not_called()
        mask.assert_not_called()
        keyring.assert_not_called()

    def test_thor_target_older_than_0_1_0_22_fails_before_anything_else(self):
        # raytone-thor-omarchy 0.1.0-20 / -21 ships the helper but none of the
        # PSEQ RTC files; installing from it would reboot to a 1970 clock.
        for rtc in ((), RTC_FILES[:1], RTC_FILES[1:]):
            with self.subTest(rtc=rtc):
                ctx = types.SimpleNamespace(
                    target=self.make_target(True, rtc=rtc), username="raytone", defer_provisioning=False
                )
                with mock.patch.object(phases_impl, "hw_platform", return_value="aarch64-thor"), \
                     mock.patch.object(phases_impl, "_runtime_populates_target_keyring") as keyring, \
                     mock.patch.object(phases_impl, "_mask_mkinitcpio_pacman_hooks") as mask, \
                     mock.patch.object(phases_impl, "_run_target_setup_command") as run, \
                     self.assertRaisesRegex(RuntimeError, "0.1.0-22") as error:
                    phases_impl.run_system_finalizer(ctx)
                for name in set(RTC_FILES) - set(rtc):
                    self.assertIn(f"/{name}", str(error.exception))
                run.assert_not_called()
                mask.assert_not_called()
                keyring.assert_not_called()

    def test_other_platforms_do_not_need_the_rtc_files(self):
        commands = self.run_finalizer("aarch64-n1x", helper=False, defer=False, rtc=())
        self.assertEqual(commands[0][0], "/usr/bin/omarchy-apply-system")

    def test_other_platforms_run_the_upstream_helper(self):
        commands = self.run_finalizer("aarch64", helper=True)
        self.assertEqual(commands[0][0], "/usr/bin/omarchy-apply-system")


class ThorTargetPackagesPreflightTest(unittest.TestCase):
    """verify_thor_target_packages inspects the image's raytone-thor-omarchy
    package before the disk is touched, so a bundle older than 0.1.0-22 stops
    there instead of in the finalizer after the disk has been wiped."""

    def mirror(self):
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / "offline"
        path.mkdir()
        return path

    def write_package(self, mirror, members, symlinks=None, name="raytone-thor-omarchy-0.1.0-30-any.pkg.tar.gz"):
        with tarfile.open(mirror / name, "w:gz") as package:
            for member in members:
                data = b"x\n"
                info = tarfile.TarInfo(member)
                info.size = len(data)
                package.addfile(info, io.BytesIO(data))
            for link, target in (symlinks or {}).items():
                info = tarfile.TarInfo(link)
                info.type = tarfile.SYMTYPE
                info.linkname = target
                package.addfile(info)
        return mirror / name

    def check(self, platform, mirror):
        with mock.patch.object(phases_impl, "hw_platform", return_value=platform):
            phases_impl.verify_thor_target_packages(mirror)

    def test_thor_with_a_complete_package_passes(self):
        mirror = self.mirror()
        self.write_package(mirror, ["usr/", HELPER, *RTC_FILES])
        self.check("aarch64-thor", mirror)

    def test_symlinked_members_must_resolve_to_a_packaged_file(self):
        mirror = self.mirror()
        self.write_package(
            mirror, [HELPER, RTC_FILES[0], "etc/cmdline.d/real.conf"],
            symlinks={RTC_FILES[1]: "real.conf"},
        )
        self.check("aarch64-thor", mirror)

        mirror = self.mirror()
        self.write_package(
            mirror, [HELPER, RTC_FILES[0]], symlinks={RTC_FILES[1]: "missing.conf"}
        )
        with self.assertRaisesRegex(RuntimeError, RTC_FILES[1]):
            self.check("aarch64-thor", mirror)

    def test_thor_package_older_than_0_1_0_22_fails_before_the_disk(self):
        for members in ((HELPER,), (HELPER, RTC_FILES[0]), (HELPER, RTC_FILES[1])):
            with self.subTest(members=members):
                mirror = self.mirror()
                self.write_package(mirror, list(members))
                with self.assertRaisesRegex(RuntimeError, "0.1.0-22") as error:
                    self.check("aarch64-thor", mirror)
                for name in set(RTC_FILES) - set(members):
                    self.assertIn(f"/{name}", str(error.exception))

    def test_thor_package_without_the_helper_fails_before_the_disk(self):
        mirror = self.mirror()
        self.write_package(mirror, list(RTC_FILES))
        with self.assertRaisesRegex(RuntimeError, HELPER):
            self.check("aarch64-thor", mirror)

    def test_thor_image_without_the_package_fails_before_the_disk(self):
        with self.assertRaisesRegex(RuntimeError, "no raytone-thor-omarchy package"):
            self.check("aarch64-thor", self.mirror())

    def test_other_platforms_are_not_checked(self):
        for platform in ("", "aarch64", "aarch64-n1x", "aarch64-gb10"):
            with self.subTest(platform=platform):
                self.check(platform, self.mirror())

    def test_prepare_install_target_runs_the_preflight_first(self):
        ctx = types.SimpleNamespace(
            is_protected=False,
            target=Path("/mnt"),
            omarchy_install={},
            user_configuration={"disk_config": {}},
            user_credentials={},
        )
        events = []

        def medium(_ctx):
            events.append("medium")
            raise RuntimeError("medium check failed")

        with mock.patch.object(phases_impl, "verify_thor_target_packages", side_effect=lambda *a: events.append("preflight")), \
             mock.patch.object(phases_impl, "free_space_plan", return_value=object()), \
             mock.patch.object(phases_impl, "verify_install_medium", side_effect=medium), \
             mock.patch.object(phases_impl, "validate_free_space_plan") as plan, \
             self.assertRaisesRegex(RuntimeError, "medium check failed"):
            phases_impl.prepare_install_target(ctx)
        self.assertEqual(events, ["preflight", "medium"])
        plan.assert_not_called()


if __name__ == "__main__":
    unittest.main()
