#!/usr/bin/python

"""Removing pre-installed xpadneo when another kernel is present."""

import subprocess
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


class XpadneoPruneTest(unittest.TestCase):
    def make_target(self, kernels: list[tuple[str, str]], pkgs: list[str]) -> types.SimpleNamespace:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        target = Path(tmp.name)
        for release, pkgbase in kernels:
            moddir = target / "usr/lib/modules" / release
            moddir.mkdir(parents=True)
            (moddir / "pkgbase").write_text(f"{pkgbase}\n")
        localdb = target / "var/lib/pacman/local"
        localdb.mkdir(parents=True)
        (localdb / "ALPM_DB_VERSION").write_text("9\n")
        for entry in pkgs:
            pkg_dir = localdb / entry
            pkg_dir.mkdir()
            (pkg_dir / "desc").write_text(f"%NAME%\n{entry.rsplit('-', 2)[0]}\n")
        return types.SimpleNamespace(target=target)

    def test_single_linux_omarchy_kernel_keeps_xpadneo(self):
        ctx = self.make_target(
            [("7.3.6-11-omarchy", "linux-omarchy")],
            ["xpadneo-0.10.5-2", "linux-omarchy-xpadneo-1:7.3.6-11"],
        )
        with mock.patch.object(phases_impl.subprocess, "run") as run:
            phases_impl._prune_xpadneo_for_other_kernels(ctx)
        run.assert_not_called()

    def test_t2_kernel_removes_prebuilt_xpadneo(self):
        ctx = self.make_target(
            [("7.3.6-11-omarchy", "linux-omarchy"), ("7.1.4-t2", "linux-t2")],
            ["xpadneo-0.10.5-2", "linux-omarchy-xpadneo-1:7.3.6-11"],
        )
        with mock.patch.object(phases_impl.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)) as run, \
                mock.patch.object(phases_impl, "info"):
            phases_impl._prune_xpadneo_for_other_kernels(ctx)
        run.assert_called_once_with(
            ["arch-chroot", str(ctx.target), "pacman", "-R", "--noconfirm", "--", "xpadneo", "linux-omarchy-xpadneo"],
            check=True,
        )

    def test_other_kernel_with_only_xpadneo_dkms_runs_nothing(self):
        ctx = self.make_target(
            [("7.1.4-t2", "linux-t2")],
            ["xpadneo-dkms-0.10.5-1"],
        )
        with mock.patch.object(phases_impl.subprocess, "run") as run:
            phases_impl._prune_xpadneo_for_other_kernels(ctx)
        run.assert_not_called()

    def test_run_system_finalizer_prunes_inside_masked_hooks(self):
        events = []
        ctx = types.SimpleNamespace(target=Path("/mnt"), username="emir", defer_provisioning=False)
        with mock.patch.object(phases_impl, "_runtime_populates_target_keyring", return_value=False), \
                mock.patch.object(phases_impl, "_target_deferred_boot_hooks", return_value=("h",)), \
                mock.patch.object(phases_impl, "_mask_mkinitcpio_pacman_hooks", side_effect=lambda *a: events.append("mask")), \
                mock.patch.object(phases_impl, "_run_target_setup_command", side_effect=lambda *a: events.append("apply")), \
                mock.patch.object(phases_impl, "_prune_xpadneo_for_other_kernels", side_effect=lambda *a: events.append("prune")), \
                mock.patch.object(phases_impl, "_unmask_mkinitcpio_pacman_hooks", side_effect=lambda *a: events.append("unmask")):
            phases_impl.run_system_finalizer(ctx)
        self.assertEqual(events, ["mask", "apply", "prune", "unmask"])


if __name__ == "__main__":
    unittest.main()
