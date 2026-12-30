#!/usr/bin/python

"""The Thor system finalizer runs the port's apply-system helper and fails
early when a Thor target lacks it, or the PSEQ RTC blacklist it ships from
0.1.0-22, instead of falling back to the upstream one."""

import sys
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


if __name__ == "__main__":
    unittest.main()
