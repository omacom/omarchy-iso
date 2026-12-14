"""Unit tests for automatic TPM2+PIN disk-unlock enrollment on normal ISO installs."""

import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "configs/airootfs/usr/share/omarchy-iso"))

try:
    from orchestrator import main as orchestrator_main, phases_impl  # noqa: E402
except ModuleNotFoundError:
    sys.modules["orchestrator.archinstall_adapter"] = types.ModuleType("orchestrator.archinstall_adapter")
    from orchestrator import main as orchestrator_main, phases_impl  # noqa: E402


def _make_ctx(target: Path, **overrides):
    defaults = dict(
        target=target,
        state_dir=target / "state",
        username="dhh",
        defer_provisioning=False,
        is_protected=False,
        authorized_keys_path=None,
        tailscale_authkey_path=None,
        oem_dir=None,
        omarchy_install={"boot": {"loader": "systemd-boot", "esp_mount": "/boot"}},
        user_configuration={},
        user_credentials={"encryption_password": "secret-passphrase"},
        state={"boot_loader": "systemd-boot"},
    )
    defaults.update(overrides)
    return types.SimpleNamespace(**defaults)


def _seed_tpm_sysfs(root: Path, driver_module: str | None = None) -> tuple[Path, Path]:
    """Create realistic /sys/class/tpmrm and /sys/class/tpm fixtures."""
    tpmrm_dir = root / "sys_tpmrm"
    tpm_dir = root / "sys_tpm"
    tpmrm_dir.mkdir(parents=True, exist_ok=True)
    tpm_dir.mkdir(parents=True, exist_ok=True)

    chip = tpm_dir / "tpm0"
    chip_dev = chip / "device"
    chip_dev.mkdir(parents=True, exist_ok=True)
    if driver_module is not None:
        mod_dir = root / "sys_modules" / driver_module
        mod_dir.mkdir(parents=True, exist_ok=True)
        drv = chip_dev / "driver"
        drv.mkdir(parents=True, exist_ok=True)
        (drv / "module").symlink_to(mod_dir)

    rm_node = tpmrm_dir / "tpmrm0"
    rm_node.mkdir(parents=True, exist_ok=True)
    # On real Linux sysfs, /sys/class/tpmrm/tpmrm0/device points to tpm0 (not the bus device).
    (rm_node / "device").symlink_to(chip)
    return tpmrm_dir, tpm_dir


def _seed_tpm2_target(
    target: Path,
    *,
    with_nosplash_console: bool = True,
    with_boot_img: bool = True,
    with_hw_gate: bool = False,
    kver: str = "7.3.6-omarchy",
):
    tool = target / "usr" / "bin" / "omarchy-luks-tpm2"
    tool.parent.mkdir(parents=True, exist_ok=True)
    tool.write_text("#!/bin/bash\n")

    if with_hw_gate:
        hw_gate = target / "usr" / "bin" / "omarchy-hw-tpm2"
        hw_gate.write_text("#!/bin/bash\n")

    plymouth = target / "usr" / "share" / "omarchy" / "default" / "splash" / "plymouth"
    plymouth.parent.mkdir(parents=True, exist_ok=True)
    if with_nosplash_console:
        plymouth.write_text(
            'ping_splash() { [ -e "${OMARCHY_TPM2_TOKEN_PLUGIN:-/usr/lib/cryptsetup/libcryptsetup-token-systemd-tpm2.so}" ]; }\n'
        )
    else:
        plymouth.write_text('case $1 in --ping) alive "$run/session.pid" ;; esac\n')

    if with_boot_img:
        loader_dir = target / "boot" / "loader"
        entries_dir = loader_dir / "entries"
        entries_dir.mkdir(parents=True, exist_ok=True)
        (loader_dir / "loader.conf").write_text("default omarchy.conf\n")
        (entries_dir / "omarchy.conf").write_text(
            f"title Omarchy\nversion {kver}\ninitrd /omarchy/initramfs.img\n"
        )
        img = target / "boot" / "omarchy" / "initramfs.img"
        img.parent.mkdir(parents=True, exist_ok=True)
        img.write_bytes(b"fake-initramfs")


def _full_initramfs_listing(*extra_modules: str) -> str:
    lines = [
        "usr/lib/cryptsetup/libcryptsetup-token-systemd-tpm2.so",
        "usr/lib/omarchy-splash/answer",
        "usr/lib/omarchy-splash/plymouth",
    ]
    lines.extend(f"usr/lib/modules/7.3.6-omarchy/kernel/drivers/char/tpm/{mod}.ko.zst" for mod in extra_modules)
    return "\n".join(lines) + "\n"


class Tpm2DiskUnlockPhaseTest(unittest.TestCase):
    def test_build_phases_schedules_tpm2_after_factory_snapshot_for_normal_installs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tpmrm_dir, tpm_dir = _seed_tpm_sysfs(root)
            ctx = _make_ctx(root / "target")
            with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                 mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                 mock.patch.object(phases_impl, "TPM2_DEV_DIR", root / "empty_dev"), \
                 mock.patch.object(phases_impl, "NODE_PACKAGES_DIR", root / "empty-node"), \
                 mock.patch.object(phases_impl, "DEV_SSH_SCRIPT", root / "no-dev-ssh"):
                names = [name for name, _ in orchestrator_main.build_phases(ctx)]

        self.assertIn("Securing disk unlock", names)
        self.assertGreater(names.index("Securing disk unlock"), names.index("Creating factory snapshot"))

    def test_build_phases_omits_tpm2_for_deferred_protected_or_no_tpm_installs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tpmrm_dir, tpm_dir = _seed_tpm_sysfs(root)
            empty_dir = root / "empty"
            empty_dir.mkdir()

            deferred_ctx = _make_ctx(root / "target", defer_provisioning=True)
            premounted_ctx = _make_ctx(root / "target", is_protected=True)
            freespace_ctx = _make_ctx(
                root / "target",
                is_protected=True,
                omarchy_install={
                    "boot": {"loader": "systemd-boot", "esp_mount": "/boot"},
                    "free_space_plan": {"disk": "/dev/nvme0n1", "start_bytes": 1024, "size_bytes": 1024},
                },
            )
            normal_ctx = _make_ctx(root / "target")
            with mock.patch.object(phases_impl, "NODE_PACKAGES_DIR", empty_dir), \
                 mock.patch.object(phases_impl, "DEV_SSH_SCRIPT", root / "no-dev-ssh"):
                with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                     mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                     mock.patch.object(phases_impl, "TPM2_DEV_DIR", empty_dir):
                    deferred_names = [name for name, _ in orchestrator_main.build_phases(deferred_ctx)]
                    premounted_names = [name for name, _ in orchestrator_main.build_phases(premounted_ctx)]
                    freespace_names = [name for name, _ in orchestrator_main.build_phases(freespace_ctx)]
                with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", empty_dir), \
                     mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", empty_dir), \
                     mock.patch.object(phases_impl, "TPM2_DEV_DIR", empty_dir):
                    no_tpm_names = [name for name, _ in orchestrator_main.build_phases(normal_ctx)]

        self.assertNotIn("Securing disk unlock", deferred_names)
        self.assertNotIn("Securing disk unlock", premounted_names)
        self.assertIn("Securing disk unlock", freespace_names)
        self.assertNotIn("Securing disk unlock", no_tpm_names)

    def test_enroll_joins_deferred_keyslot_and_pipes_passphrase_on_stdin(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "target"
            _seed_tpm2_target(target)
            tpmrm_dir, tpm_dir = _seed_tpm_sysfs(root, "tpm_crb")

            events = []

            def fake_join(ctx):
                events.append("join")

            def fake_run(cmd, **kwargs):
                if cmd[0] == "lsinitcpio":
                    return subprocess.CompletedProcess(cmd, 0, _full_initramfs_listing("tpm_crb"), "")
                events.append(("run", cmd, kwargs))
                return subprocess.CompletedProcess(cmd, 0, b"", b"")

            ctx = _make_ctx(target)
            with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                 mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                 mock.patch.object(phases_impl, "TPM2_DEV_DIR", root / "empty"), \
                 mock.patch.object(phases_impl, "_join_luks_keyslot_enroll", side_effect=fake_join), \
                 mock.patch.object(phases_impl.subprocess, "run", side_effect=fake_run):
                phases_impl.enroll_tpm2_disk_unlock(ctx)

        self.assertEqual(events[0], "join")
        tag, cmd, kwargs = events[1]
        self.assertEqual(tag, "run")
        self.assertEqual(
            cmd,
            [
                "arch-chroot",
                str(target),
                "env",
                "OMARCHY_PATH=/usr/share/omarchy",
                "/usr/bin/omarchy-luks-tpm2",
                "enroll",
                "--stage-for",
                "dhh",
            ],
        )
        self.assertNotIn("secret-passphrase", " ".join(cmd))
        self.assertEqual(kwargs["input"], b"secret-passphrase\x00secret-passphrase\x00")
        self.assertFalse(kwargs["check"])

    def test_enroll_prefers_user_credentials_password_over_stale_disk_config(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "target"
            _seed_tpm2_target(target)
            tpmrm_dir, tpm_dir = _seed_tpm_sysfs(root)

            seen_input = []

            def fake_run(cmd, **kwargs):
                if cmd[0] == "lsinitcpio":
                    return subprocess.CompletedProcess(cmd, 0, _full_initramfs_listing(), "")
                seen_input.append(kwargs["input"])
                return subprocess.CompletedProcess(cmd, 0, b"", b"")

            ctx = _make_ctx(
                target,
                user_configuration={
                    "disk_config": {"disk_encryption": {"encryption_password": "stale-config-password"}},
                },
                user_credentials={"encryption_password": "effective-cidata-password"},
            )
            with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                 mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                 mock.patch.object(phases_impl, "TPM2_DEV_DIR", root / "empty"), \
                 mock.patch.object(phases_impl, "_join_luks_keyslot_enroll"), \
                 mock.patch.object(phases_impl.subprocess, "run", side_effect=fake_run):
                phases_impl.enroll_tpm2_disk_unlock(ctx)

        self.assertEqual(seen_input, [b"effective-cidata-password\x00effective-cidata-password\x00"])

    def test_enroll_checks_real_tpm_chip_driver_and_per_kernel_builtins(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "target"
            _seed_tpm2_target(target, with_nosplash_console=True, kver="7.3.6-omarchy")
            tpmrm_dir, tpm_dir = _seed_tpm_sysfs(root, "tpm_tis_i2c_cr50")

            # Another installed kernel builds in tpm_tis_i2c_cr50, but the booted
            # image's kernel (7.3.6-omarchy) does NOT. Enrollment must still require
            # tpm_tis_i2c_cr50 inside 7.3.6-omarchy's initramfs.
            other_kver = target / "usr" / "lib" / "modules" / "7.4.0-other"
            other_kver.mkdir(parents=True)
            (other_kver / "modules.builtin").write_text("kernel/drivers/char/tpm/tpm_tis_i2c_cr50.ko\n")
            booted_kver = target / "usr" / "lib" / "modules" / "7.3.6-omarchy"
            booted_kver.mkdir(parents=True)
            (booted_kver / "modules.builtin").write_text("kernel/drivers/char/tpm/tpm_crb.ko\n")

            ctx = _make_ctx(target)
            chroot_calls = []

            def fake_run_missing_driver(cmd, **kwargs):
                if cmd[0] == "lsinitcpio":
                    return subprocess.CompletedProcess(cmd, 0, _full_initramfs_listing("tpm_tis", "tpm_crb"), "")
                chroot_calls.append(cmd)
                return subprocess.CompletedProcess(cmd, 0, b"", b"")

            with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                 mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                 mock.patch.object(phases_impl, "TPM2_DEV_DIR", root / "empty"), \
                 mock.patch.object(phases_impl.subprocess, "run", side_effect=fake_run_missing_driver):
                phases_impl.enroll_tpm2_disk_unlock(ctx)
            self.assertEqual(chroot_calls, [])

            # Once the deployed initramfs carries tpm_tis_i2c_cr50, enrollment runs.
            def fake_run_with_driver(cmd, **kwargs):
                if cmd[0] == "lsinitcpio":
                    return subprocess.CompletedProcess(cmd, 0, _full_initramfs_listing("tpm_tis_i2c_cr50"), "")
                chroot_calls.append(cmd)
                return subprocess.CompletedProcess(cmd, 0, b"", b"")

            with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                 mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                 mock.patch.object(phases_impl, "TPM2_DEV_DIR", root / "empty"), \
                 mock.patch.object(phases_impl, "_join_luks_keyslot_enroll"), \
                 mock.patch.object(phases_impl.subprocess, "run", side_effect=fake_run_with_driver):
                phases_impl.enroll_tpm2_disk_unlock(ctx)
            self.assertEqual(len(chroot_calls), 1)

            # Without no-splash TPM2 console fallback in runtime plymouth, enrollment skips.
            chroot_calls.clear()
            _seed_tpm2_target(target, with_nosplash_console=False)
            with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                 mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                 mock.patch.object(phases_impl, "TPM2_DEV_DIR", root / "empty"), \
                 mock.patch.object(phases_impl.subprocess, "run", side_effect=fake_run_with_driver):
                phases_impl.enroll_tpm2_disk_unlock(ctx)
            self.assertEqual(chroot_calls, [])

    def test_finds_xbootldr_systemd_boot_and_non_uki_limine_images(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # 1. XBOOTLDR beside Windows ESP (/efi has loader.conf, /boot has entry + initramfs).
            xtarget = root / "xboot_target"
            _seed_tpm2_target(xtarget, with_boot_img=False)
            (xtarget / "efi" / "loader").mkdir(parents=True)
            (xtarget / "efi" / "loader" / "loader.conf").write_text("default omarchy.conf\n")
            (xtarget / "boot" / "loader" / "entries").mkdir(parents=True)
            (xtarget / "boot" / "loader" / "entries" / "omarchy.conf").write_text(
                "title Omarchy\nversion 7.3.6-omarchy\ninitrd /omarchy/initramfs.img\n"
            )
            ximg = xtarget / "boot" / "omarchy" / "initramfs.img"
            ximg.parent.mkdir(parents=True)
            ximg.write_bytes(b"fake-initramfs")
            xctx = _make_ctx(
                xtarget,
                omarchy_install={"boot": {"loader": "systemd-boot", "esp_mount": "/efi", "xbootldr_mount": "/boot"}},
            )
            self.assertEqual(phases_impl._target_boot_initrd_paths(xctx), [(ximg, "7.3.6-omarchy")])

            # 2. Non-UKI / BIOS Limine with module_path in limine.conf.
            ltarget = root / "limine_target"
            _seed_tpm2_target(ltarget, with_boot_img=False)
            limg = ltarget / "boot" / "machine" / "7.2" / "initramfs"
            limg.parent.mkdir(parents=True)
            limg.write_bytes(b"fake-initramfs")
            (ltarget / "boot" / "limine.conf").write_text(
                "/+Omarchy\n"
                "    //linux-omarchy\n"
                "    protocol: linux\n"
                "    path: boot():/machine/7.2/vmlinuz#1111\n"
                "    module_path: boot():/machine/7.2/initramfs#abcd\n"
            )
            lctx = _make_ctx(
                ltarget,
                omarchy_install={"boot": {"loader": "limine", "esp_mount": "/boot"}},
                state={"boot_loader": "limine"},
            )
            self.assertEqual(phases_impl._target_boot_initrd_paths(lctx), [(limg, None)])

    def test_enroll_skips_cleanly_when_runtime_lacks_tool_or_enrollment_exits_nonzero(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "target"
            tpmrm_dir, tpm_dir = _seed_tpm_sysfs(root)
            ctx = _make_ctx(target)

            with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                 mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                 mock.patch.object(phases_impl, "TPM2_DEV_DIR", root / "empty"), \
                 mock.patch.object(phases_impl.subprocess, "run") as run_mock:
                phases_impl.enroll_tpm2_disk_unlock(ctx)
            run_mock.assert_not_called()

            _seed_tpm2_target(target)

            def fake_run_fail(cmd, **kwargs):
                if cmd[0] == "lsinitcpio":
                    return subprocess.CompletedProcess(cmd, 0, _full_initramfs_listing(), "")
                return subprocess.CompletedProcess(cmd, 1, b"", b"")

            with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                 mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                 mock.patch.object(phases_impl, "TPM2_DEV_DIR", root / "empty"), \
                 mock.patch.object(phases_impl.subprocess, "run", side_effect=fake_run_fail):
                # Non-zero exit must be best-effort and never abort the install.
                phases_impl.enroll_tpm2_disk_unlock(ctx)

    def test_enroll_delegates_to_target_hw_gate_and_skips_with_reason_on_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "target"
            _seed_tpm2_target(target, with_hw_gate=True)
            tpmrm_dir, tpm_dir = _seed_tpm_sysfs(root, "tpm_tis")
            ctx = _make_ctx(target)

            calls = []
            messages = []

            def fake_run(cmd, **kwargs):
                calls.append((cmd, kwargs))
                return subprocess.CompletedProcess(
                    cmd,
                    1,
                    "",
                    "\n  tpm2: spec revision 1.16 < 1.38 (IFX)\nsecond line\n",
                )

            with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                 mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                 mock.patch.object(phases_impl, "TPM2_DEV_DIR", root / "empty"), \
                 mock.patch.object(phases_impl, "_deployed_initramfs_supports_tpm2", return_value=(True, "")) as initramfs_mock, \
                 mock.patch.object(phases_impl, "_join_luks_keyslot_enroll") as join_mock, \
                 mock.patch.object(phases_impl, "info", side_effect=messages.append), \
                 mock.patch.object(phases_impl.subprocess, "run", side_effect=fake_run):
                phases_impl.enroll_tpm2_disk_unlock(ctx)

            self.assertEqual(len(calls), 1)
            cmd, kwargs = calls[0]
            self.assertEqual(
                cmd,
                [
                    "arch-chroot",
                    str(target),
                    "env",
                    "OMARCHY_PATH=/usr/share/omarchy",
                    "/usr/bin/omarchy-hw-tpm2",
                    "--auto",
                ],
            )
            self.assertTrue(kwargs.get("capture_output"))
            self.assertTrue(kwargs.get("text"))
            self.assertFalse(kwargs.get("check"))
            initramfs_mock.assert_not_called()
            join_mock.assert_not_called()
            self.assertEqual(
                messages,
                ["› TPM2+PIN disk unlock skipped (tpm2: spec revision 1.16 < 1.38 (IFX)); keeping passphrase unlock"],
            )

            # Empty stderr falls back to exit code.
            messages.clear()

            def fake_run_empty_stderr(cmd, **kwargs):
                return subprocess.CompletedProcess(cmd, 2, "", "   \n")

            with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                 mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                 mock.patch.object(phases_impl, "TPM2_DEV_DIR", root / "empty"), \
                 mock.patch.object(phases_impl, "_deployed_initramfs_supports_tpm2", return_value=(True, "")) as initramfs_mock, \
                 mock.patch.object(phases_impl, "info", side_effect=messages.append), \
                 mock.patch.object(phases_impl.subprocess, "run", side_effect=fake_run_empty_stderr):
                phases_impl.enroll_tpm2_disk_unlock(ctx)

            initramfs_mock.assert_not_called()
            self.assertEqual(
                messages,
                ["› TPM2+PIN disk unlock skipped (exit 2); keeping passphrase unlock"],
            )

    def test_enroll_proceeds_when_target_hw_gate_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "target"
            _seed_tpm2_target(target)
            # Symlink target does not resolve outside chroot; is_symlink() must still detect it.
            (target / "usr" / "bin" / "omarchy-hw-tpm2").symlink_to("/usr/share/omarchy/bin/omarchy-hw-tpm2")
            tpmrm_dir, tpm_dir = _seed_tpm_sysfs(root, "tpm_crb")
            ctx = _make_ctx(target)

            events = []

            def fake_run(cmd, **kwargs):
                if cmd[-2:] == ["/usr/bin/omarchy-hw-tpm2", "--auto"]:
                    events.append("hw_gate")
                    return subprocess.CompletedProcess(cmd, 0, "", "")
                if cmd[0] == "lsinitcpio":
                    events.append("initramfs")
                    return subprocess.CompletedProcess(cmd, 0, _full_initramfs_listing("tpm_crb"), "")
                events.append("enroll")
                return subprocess.CompletedProcess(cmd, 0, b"", b"")

            with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                 mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                 mock.patch.object(phases_impl, "TPM2_DEV_DIR", root / "empty"), \
                 mock.patch.object(phases_impl, "_join_luks_keyslot_enroll", side_effect=lambda _ctx: events.append("join")), \
                 mock.patch.object(phases_impl.subprocess, "run", side_effect=fake_run):
                phases_impl.enroll_tpm2_disk_unlock(ctx)

            self.assertEqual(events, ["hw_gate", "initramfs", "join", "enroll"])

    def test_enroll_degrades_cleanly_when_target_lacks_hw_gate(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "target"
            _seed_tpm2_target(target, with_hw_gate=False)
            tpmrm_dir, tpm_dir = _seed_tpm_sysfs(root)
            ctx = _make_ctx(target)

            seen_cmds = []

            def fake_run(cmd, **kwargs):
                seen_cmds.append(cmd)
                if cmd[0] == "lsinitcpio":
                    return subprocess.CompletedProcess(cmd, 0, _full_initramfs_listing(), "")
                return subprocess.CompletedProcess(cmd, 0, b"", b"")

            with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                 mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                 mock.patch.object(phases_impl, "TPM2_DEV_DIR", root / "empty"), \
                 mock.patch.object(phases_impl, "_join_luks_keyslot_enroll"), \
                 mock.patch.object(phases_impl.subprocess, "run", side_effect=fake_run):
                phases_impl.enroll_tpm2_disk_unlock(ctx)

            self.assertFalse(any("/usr/bin/omarchy-hw-tpm2" in cmd for cmd in seen_cmds))
            self.assertTrue(any("/usr/bin/omarchy-luks-tpm2" in cmd for cmd in seen_cmds))

    def test_enroll_logs_stderr_reason_when_luks_tpm2_enroll_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "target"
            _seed_tpm2_target(target)
            tpmrm_dir, tpm_dir = _seed_tpm_sysfs(root)
            ctx = _make_ctx(target)

            messages = []

            def fake_run(cmd, **kwargs):
                if cmd[0] == "lsinitcpio":
                    return subprocess.CompletedProcess(cmd, 0, _full_initramfs_listing(), "")
                return subprocess.CompletedProcess(
                    cmd,
                    1,
                    b"",
                    b"\n  omarchy-luks-tpm2: TPM2 seal verification failed\nextra details\n",
                )

            with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                 mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                 mock.patch.object(phases_impl, "TPM2_DEV_DIR", root / "empty"), \
                 mock.patch.object(phases_impl, "_join_luks_keyslot_enroll"), \
                 mock.patch.object(phases_impl, "info", side_effect=messages.append), \
                 mock.patch.object(phases_impl.subprocess, "run", side_effect=fake_run):
                phases_impl.enroll_tpm2_disk_unlock(ctx)

            self.assertEqual(
                messages,
                [
                    "› TPM2+PIN disk unlock skipped "
                    "(exit 1: omarchy-luks-tpm2: TPM2 seal verification failed); keeping passphrase unlock"
                ],
            )

    def test_deployed_initramfs_supports_builtin_auxiliary_bus_tpm_driver(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "target"
            _seed_tpm2_target(target)

            # Qualcomm Snapdragon tpm_qcom_spss / tpm_qcom_ftpm sits on auxiliary_bus
            # and is built into the kernel (=y), so driver/ exists without driver/module.
            aux_bus = root / "sys_bus_auxiliary"
            aux_drv = aux_bus / "drivers" / "tpm_qcom_spss"
            aux_drv.mkdir(parents=True)
            aux_dev = root / "sys_devices" / "qcom_spss.tpm.0"
            aux_dev.mkdir(parents=True)
            (aux_dev / "subsystem").symlink_to(aux_bus)
            (aux_dev / "driver").symlink_to(aux_drv)

            tpm_dir = root / "sys_tpm"
            chip = tpm_dir / "tpm0"
            chip.mkdir(parents=True)
            (chip / "device").symlink_to(aux_dev)

            tpmrm_dir = root / "sys_tpmrm"
            rm_node = tpmrm_dir / "tpmrm0"
            rm_node.mkdir(parents=True)
            (rm_node / "device").symlink_to(chip)

            ctx = _make_ctx(target)

            def fake_run(cmd, **kwargs):
                if cmd[0] == "lsinitcpio":
                    return subprocess.CompletedProcess(cmd, 0, _full_initramfs_listing(), "")
                raise AssertionError(f"unexpected command: {cmd}")

            with mock.patch.object(phases_impl, "TPM2_SYSFS_DIR", tpmrm_dir), \
                 mock.patch.object(phases_impl, "TPM2_CHIP_SYSFS_DIR", tpm_dir), \
                 mock.patch.object(phases_impl, "TPM2_DEV_DIR", root / "empty"), \
                 mock.patch.object(phases_impl.subprocess, "run", side_effect=fake_run):
                self.assertEqual(phases_impl._tpm2_driver_modules(), set())
                self.assertEqual(phases_impl._deployed_initramfs_supports_tpm2(ctx), (True, ""))

    def test_factory_scrub_paths_include_tpm2_state(self):
        self.assertIn("var/lib/omarchy/tpm2", phases_impl.FACTORY_SCRUB_PATHS)
        self.assertIn("var/lib/omarchy/tpm2.pending", phases_impl.FACTORY_SCRUB_PATHS)


if __name__ == "__main__":
    unittest.main()
