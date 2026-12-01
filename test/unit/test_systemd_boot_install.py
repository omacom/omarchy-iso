"""UEFI x86_64 installs boot through systemd-boot.

The image carries Limine's stack (omarchy-boot), which BIOS installs keep. A
UEFI install swaps it for omarchy-boot-systemd, puts systemd-boot on the ESP
with an "Omarchy Boot" entry, writes the cmdline where systemd-boot's boot
images read it, and has omarchy-boot-switch install build those images at the
end. validate_boot checks what the firmware will find. Tested against a
synthesised target and ESP, with pacman, arch-chroot and efibootmgr recorded
instead of run.
"""

import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "configs/airootfs/usr/share/omarchy-iso"))
sys.path.insert(0, str(ROOT / "test/unit"))
sys.modules.setdefault("orchestrator.archinstall_adapter", types.ModuleType("orchestrator.archinstall_adapter"))
from orchestrator import phases_impl as phases  # noqa: E402
from orchestrator.uki_cmdline import read_cmdline  # noqa: E402
from test_uki_cmdline import uki  # noqa: E402

MACHINE_ID = "0123456789abcdef0123456789abcdef"
CMDLINE = "cryptdevice=PARTUUID=p:root root=/dev/mapper/root zswap.enabled=0 rootflags=subvol=@ rw rootfstype=btrfs"


class SystemdBootInstallTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name) / "target"
        self.mirror = Path(temporary.name) / "mirror"
        self.mirror.mkdir(parents=True)
        (self.mirror / "omarchy-boot-systemd-1-1-x86_64.pkg.tar.zst").write_text("package")
        self.ctx = types.SimpleNamespace(
            target=self.root, state={}, omarchy_install={"storage": {"kernel": "linux-omarchy"}},
            user_configuration={}, is_protected=False, defer_provisioning=False,
        )
        self.has_uefi = True
        self.apple = False
        self.commands = []
        for patch in (
            mock.patch.object(phases, "OFFLINE_MIRROR", self.mirror),
            mock.patch.object(phases.platform, "machine", return_value="x86_64"),
            mock.patch.object(phases.arch, "has_uefi", lambda: self.has_uefi, create=True),
            mock.patch.object(phases, "_is_apple_t2_hardware", lambda: self.apple),
            mock.patch.object(phases.subprocess, "run", self.record),
            mock.patch.dict(phases.os.environ, {}, clear=False),
        ):
            patch.start()
            self.addCleanup(patch.stop)
        phases.os.environ.pop("OMARCHY_ISO_BOOT_LOADER", None)

    def record(self, command, **_kwargs):
        self.commands.append(list(command))
        return types.SimpleNamespace(returncode=0, stdout="", stderr="")

    def write(self, name, data):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(data, bytes):
            path.write_bytes(data)
        else:
            path.write_text(data)
        return path

    def installed(self):
        """What omarchy-boot-switch install leaves on a full-disk install."""
        self.write("etc/machine-id", MACHINE_ID + "\n")
        self.write("etc/kernel/cmdline", CMDLINE + "\n")
        self.write("etc/fstab", "UUID=x /var/lib/omarchy/boot btrfs subvol=/@omarchy-boot 0 0\n")
        self.write("boot/EFI/systemd/systemd-bootx64.efi", "loader")
        self.write("boot/EFI/BOOT/BOOTX64.EFI", "loader")
        self.write("boot/loader/loader.conf", "timeout 0\n")
        self.write(f"boot/EFI/Linux/omarchy-{MACHINE_ID[:8]}-linux-omarchy-abc123.efi", uki(CMDLINE.encode()))
        self.write("usr/lib/modules/7.2/pkgbase", "linux-omarchy\n")
        self.write("usr/lib/modules/7.2/build/include/config/kernel.release", "7.2\n")

    def validate(self):
        efi = {"entries": {"0003": f"Omarchy Boot\tHD(1,GPT,guid,0x800,0x1000)/\\EFI\\systemd\\systemd-bootx64.efi"}, "order": ["0003"]}
        with mock.patch.object(phases, "_assert_boot_hooks_restored"), \
                mock.patch.object(phases, "_validate_kernel_headers"), \
                mock.patch.object(phases, "_validate_package_signing"), \
                mock.patch.object(phases, "_mounted_partition_guid", return_value="guid"), \
                mock.patch.object(phases, "_read_efibootmgr", return_value=efi):
            phases.validate_boot(self.ctx)

    def test_uefi_x86_installs_get_systemd_boot(self):
        self.assertEqual(phases._boot_loader(self.ctx), "systemd-boot")

    def test_bios_an_override_or_a_mirror_without_the_stack_keep_limine(self):
        for setup in (
            lambda: setattr(self, "has_uefi", False),
            lambda: phases.os.environ.__setitem__("OMARCHY_ISO_BOOT_LOADER", "limine"),
            lambda: self.ctx.omarchy_install.__setitem__("boot", {"loader": "limine"}),
            lambda: (self.mirror / "omarchy-boot-systemd-1-1-x86_64.pkg.tar.zst").unlink(),
        ):
            with self.subTest(setup=setup):
                self.setUp()
                setup()
                self.assertEqual(phases._boot_loader(self.ctx), "limine")

    def test_installs_into_existing_partitions_keep_limine(self):
        # A free-space install beside another system is one of them.
        self.ctx.is_protected = True
        self.ctx.omarchy_install["free_space_plan"] = {"disk": "/dev/vda"}
        self.assertEqual(phases._boot_loader(self.ctx), "limine")
        self.ctx.state.clear()
        self.ctx.omarchy_install["boot"] = {"loader": "systemd-boot"}
        self.assertEqual(phases._boot_loader(self.ctx), "systemd-boot")

    def test_intel_macs_keep_limine_as_omarchy_boot_switch_keeps_them(self):
        for setup in (
            lambda: setattr(self, "apple", True),
            lambda: self.ctx.user_configuration.__setitem__("kernels", ["linux-t2"]),
        ):
            with self.subTest(setup=setup):
                self.setUp()
                setup()
                self.assertEqual(phases._boot_loader(self.ctx), "limine")

    def test_aarch64_uefi_installs_get_systemd_boot_with_the_console_on_screen(self):
        luks_tuning = types.ModuleType("orchestrator.luks_tuning")
        luks_tuning.with_cmdline_options = lambda cmdline: f"{cmdline} rd.luks.name=p=root"
        with mock.patch.object(phases.platform, "machine", return_value="aarch64"), \
                mock.patch.dict(sys.modules, {"orchestrator.luks_tuning": luks_tuning}):
            self.assertEqual(phases._boot_loader(self.ctx), "systemd-boot")
            phases._write_limine_defaults(self.ctx, CMDLINE, esp_mount="/boot")
        self.assertEqual((self.root / "etc/cmdline.d/00-omarchy-console.conf").read_text(), "console=tty0 acpi=nospcr\n")
        self.assertFalse((self.root / "etc/limine-entry-tool.d").exists())

    def test_an_n1x_boot_image_keeps_the_console_off_the_serial_port(self):
        self.installed()
        with mock.patch.object(phases, "_installed_arm_platform", return_value="n1x"):
            with self.assertRaisesRegex(RuntimeError, "console=tty0 acpi=nospcr"):
                self.validate()
            (self.root / f"boot/EFI/Linux/omarchy-{MACHINE_ID[:8]}-linux-omarchy-abc123.efi").write_bytes(
                uki(f"{CMDLINE} console=tty0 acpi=nospcr".encode()))
            self.validate()

    def test_the_stack_swap_replaces_limine_s_packages(self):
        seen_hooks = []

        def record_hooks(command, **_kwargs):
            self.commands.append(list(command))
            if "--hookdir" in command:
                hookdir = Path(command[command.index("--hookdir") + 1])
                seen_hooks.append({
                    p.name: p.readlink() for p in hookdir.iterdir() if p.is_symlink()
                })
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        with mock.patch.object(phases.subprocess, "run", record_hooks):
            phases._install_systemd_boot_stack(self.ctx)
        self.assertEqual(len(self.commands), 1)
        swap = self.commands[0]
        self.assertEqual(swap[:3], ["pacman", "--root", str(self.root)])
        self.assertIn("--ask=4", swap)
        self.assertIn("--hookdir", swap)
        self.assertEqual(swap[-1], "omarchy-boot-systemd")
        self.assertEqual(
            set(seen_hooks[0]),
            set(phases.SYSTEMD_BOOT_SWAP_MASKED_HOOKS),
        )
        self.assertTrue(all(target == Path("/dev/null") for target in seen_hooks[0].values()))

    def test_the_stack_swap_still_removes_limine_when_the_package_does_not_conflict_with_it(self):
        self.write("var/lib/pacman/local/limine-9.0-1/desc", "%NAME%\nlimine\n")
        phases._install_systemd_boot_stack(self.ctx)
        self.assertEqual(len(self.commands), 2)
        self.assertEqual(self.commands[1][:3], ["pacman", "--root", str(self.root)])
        self.assertIn("--hookdir", self.commands[1])
        self.assertEqual(self.commands[1][-2:], ["-R", "limine"])

    def test_the_stack_swap_refreshes_stale_offline_db_before_running_pacman(self):
        self.write("var/lib/pacman/sync/offline.db", b"stale-pre-recompress-db")
        (self.mirror / "offline.db.tar.gz").write_bytes(b"recompressed-db-bytes")
        (self.mirror / "offline.db").symlink_to("offline.db.tar.gz")
        db_seen_by_pacman = []

        def record_db(command, **_kwargs):
            self.commands.append(list(command))
            db_seen_by_pacman.append((self.root / "var/lib/pacman/sync/offline.db").read_bytes())
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        with mock.patch.object(phases.subprocess, "run", record_db):
            phases._install_systemd_boot_stack(self.ctx)

        self.assertEqual(db_seen_by_pacman, [b"recompressed-db-bytes"])

    def test_the_loader_goes_on_the_esp_with_an_omarchy_boot_entry(self):
        self.write("usr/lib/systemd/boot/efi/systemd-bootx64.efi", "loader")
        with mock.patch.object(phases, "_register_limine_efi_entry") as register:
            phases._install_limine_efi(self.ctx, esp_mount="/boot", disk=Path("/dev/vda"), part=1)
        self.assertTrue((self.root / "boot/EFI/systemd/systemd-bootx64.efi").is_file())
        self.assertFalse((self.root / "etc/pacman.d/hooks/99-omarchy-limine.hook").exists())
        register.assert_called_once()
        self.assertEqual(register.call_args.args[2], "\\EFI\\systemd\\systemd-bootx64.efi")
        self.assertEqual(register.call_args.kwargs["label"], "Omarchy Boot")

    def test_the_cmdline_goes_where_systemd_boot_s_images_read_it(self):
        luks_tuning = types.ModuleType("orchestrator.luks_tuning")
        luks_tuning.with_cmdline_options = lambda cmdline: f"{cmdline} rd.luks.name=p=root"
        with mock.patch.dict(sys.modules, {"orchestrator.luks_tuning": luks_tuning}):
            phases._write_limine_defaults(self.ctx, CMDLINE, esp_mount="/boot")
        written = (self.root / "etc/kernel/cmdline").read_text()
        self.assertIn("root=/dev/mapper/root", written)
        self.assertIn(phases.CONSOLE_NO_ANSI_QUERY, written)
        self.assertFalse((self.root / "etc/default/limine").exists())
        self.assertFalse((self.root / "boot/limine.conf").exists())
        self.assertTrue(self.ctx.state["boot_fallback"])

    def test_omarchy_boot_switch_install_builds_the_boot_images(self):
        self.write("etc/snapper/configs/root", "")
        self.write("etc/kernel/cmdline", CMDLINE + "\n")
        self.ctx.state["boot_fallback"] = False
        with mock.patch.object(phases, "_drop_initramfs_modules_the_kernel_lacks"), \
                mock.patch.object(phases, "_is_apple_t2_hardware", return_value=False):
            phases.finalize_boot(self.ctx)
        self.assertIn(
            ["arch-chroot", str(self.root), "env", "OMARCHY_BOOT_ESP=/boot",
             "omarchy-boot-switch", "install", "--no-efi-register", "--no-fallback"],
            self.commands,
        )

    def test_a_pre_mounted_install_s_esp_at_efi_reaches_the_install(self):
        self.write("etc/snapper/configs/root", "")
        self.write("etc/kernel/cmdline", CMDLINE + "\n")
        self.ctx.omarchy_install["boot"] = {"esp_mount": "/efi"}
        with mock.patch.object(phases, "_drop_initramfs_modules_the_kernel_lacks"), \
                mock.patch.object(phases, "_is_apple_t2_hardware", return_value=False):
            phases.finalize_boot(self.ctx)
        self.assertTrue(any("OMARCHY_BOOT_ESP=/efi" in command for command in self.commands))
        self.assertFalse(any("limine" in " ".join(command) for command in self.commands))

    def test_system_setup_defers_both_of_omarchy_boot_systemd_s_hooks(self):
        hooks = self.root / "etc/pacman.d/hooks"
        for name in ("60-mkinitcpio-remove.hook", "90-mkinitcpio-install.hook"):
            self.write(f"etc/pacman.d/hooks/{name}", "[Trigger]\n")
        masked = []

        def setup(_ctx, _cmd, **_kwargs):
            masked.extend(sorted(p.name for p in hooks.iterdir() if phases._is_devnull_symlink(p)))

        self.ctx.username = "omarchy"
        with mock.patch.object(phases, "_runtime_populates_target_keyring", return_value=False), \
                mock.patch.object(phases, "_run_target_setup_command", setup):
            phases.run_system_finalizer(self.ctx)
        self.assertEqual(masked, ["60-mkinitcpio-remove.hook", "90-mkinitcpio-install.hook"])
        self.assertEqual((hooks / "60-mkinitcpio-remove.hook").read_text(), "[Trigger]\n")
        phases._assert_boot_hooks_restored(self.ctx)

    def test_oem_scripts_run_with_the_boot_store_mounted(self):
        scripts = self.root.parent / "oem/scripts"
        scripts.mkdir(parents=True)
        (scripts / "10-firmware.sh").write_text("pacman -S --noconfirm some-firmware\n")
        self.ctx.oem_dir = scripts.parent
        runs = []
        with mock.patch.object(phases, "_join_target_keyring_init"), \
                mock.patch.object(phases, "_run_target_setup_command",
                                  lambda _ctx, cmd, **kwargs: runs.append((cmd, kwargs))):
            phases.run_oem_setup(self.ctx)
            self.ctx.state["boot_loader"] = "limine"
            phases.run_oem_setup(self.ctx)
        script = ["/bin/bash", f"/{phases.OEM_SCRIPTS_TARGET_DIR}/10-firmware.sh"]
        (systemd_boot, kwargs), (limine, limine_kwargs) = runs
        self.assertEqual(systemd_boot[:4], ["env", "OMARCHY_BOOT_ESP=/boot", "/bin/bash", "-c"])
        self.assertIn("mount /var/lib/omarchy/boot", systemd_boot[4])
        self.assertEqual(systemd_boot[-2:], script)
        self.assertEqual(kwargs, {"private_mounts": True})
        self.assertEqual((limine, limine_kwargs), (script, {}))

    def test_a_complete_install_validates(self):
        self.installed()
        self.validate()

    def test_validation_wants_a_boot_image_with_the_install_s_cmdline(self):
        self.installed()
        (self.root / f"boot/EFI/Linux/omarchy-{MACHINE_ID[:8]}-linux-omarchy-abc123.efi").write_bytes(uki(b"root=/dev/sda2 rw"))
        with self.assertRaisesRegex(RuntimeError, "cryptdevice"):
            self.validate()
        (self.root / f"boot/EFI/Linux/omarchy-{MACHINE_ID[:8]}-linux-omarchy-abc123.efi").unlink()
        with self.assertRaisesRegex(RuntimeError, "no boot image"):
            self.validate()

    def test_a_damaged_boot_image_fails_validation_next_to_a_good_one(self):
        self.installed()
        self.write(f"boot/EFI/Linux/omarchy-{MACHINE_ID[:8]}-linux-omarchy-zzz999.efi", b"not a PE image")
        with self.assertRaisesRegex(RuntimeError, "no readable cmdline"):
            self.validate()

    def test_validation_wants_systemd_boot_itself_beside_another_system_s_fallback_loader(self):
        self.installed()
        self.ctx.is_protected = True
        self.ctx.omarchy_install["boot"] = {"enable_fallback": False, "loader": "systemd-boot"}
        (self.root / "boot/EFI/systemd/systemd-bootx64.efi").unlink()
        with mock.patch.object(phases, "_validate_pre_mounted_filesystems"), \
                self.assertRaisesRegex(RuntimeError, "systemd-bootx64.efi missing"):
            self.validate()

    def test_a_boot_image_cut_short_inside_its_cmdline_is_refused(self):
        self.installed()
        image = self.root / f"boot/EFI/Linux/omarchy-{MACHINE_ID[:8]}-linux-omarchy-abc123.efi"
        image.write_bytes(image.read_bytes()[:0x400 + CMDLINE.index("rootflags")])
        self.assertIsNone(read_cmdline(image))
        with self.assertRaisesRegex(RuntimeError, "no readable cmdline"):
            self.validate()

    def test_the_esp_is_where_the_installer_mounted_it(self):
        luks_tuning = types.ModuleType("orchestrator.luks_tuning")
        luks_tuning.with_cmdline_options = lambda cmdline: f"{cmdline} rd.luks.name=p=root"
        with mock.patch.dict(sys.modules, {"orchestrator.luks_tuning": luks_tuning}):
            phases._write_limine_defaults(self.ctx, CMDLINE, esp_mount="/efi")
        self.write("etc/snapper/configs/root", "")
        with mock.patch.object(phases, "_drop_initramfs_modules_the_kernel_lacks"):
            phases.finalize_boot(self.ctx)
        self.assertTrue(any("OMARCHY_BOOT_ESP=/efi" in command for command in self.commands))
        self.installed()
        (self.root / "boot").rename(self.root / "efi")
        self.validate()

    def test_validation_wants_the_boot_store_mounted_at_boot(self):
        self.installed()
        self.write("etc/fstab", "UUID=x / btrfs subvol=/@ 0 0\n")
        with self.assertRaisesRegex(RuntimeError, "boot store"):
            self.validate()

    def test_the_provisioning_unlock_is_a_cmdline_drop_in(self):
        self.ctx.omarchy_install["provisioning"] = {}
        provisioning = self.root / "var/lib/omarchy/provisioning"
        provisioning.mkdir(parents=True)
        with mock.patch.object(phases, "_provision_encryption_password", return_value="secret"):
            phases._stage_provisioning_luks_unlock(self.ctx, provisioning)
        self.assertEqual(
            (self.root / "etc/cmdline.d/99-omarchy-provisioning-unlock.conf").read_text(),
            "cryptkey=rootfs:/etc/omarchy/provisioning.key\n",
        )
        self.assertFalse((self.root / "etc/limine-entry-tool.d/99-omarchy-provisioning-unlock.conf").exists())
        self.assertIn("etc/cmdline.d/99-omarchy-provisioning-unlock.conf", phases.FACTORY_SCRUB_PATHS)

    def test_unreadable_prebuilt_kernel_record_still_finalizes_and_prefers_selected_kernel(self):
        self.write("etc/snapper/configs/root", "")
        self.write("etc/kernel/cmdline", CMDLINE + "\n")
        self.write("var/lib/omarchy-iso/prebuilt-uki.kernel", b"linux\xe9\n")
        self.write("usr/lib/modules/7.3-omarchy/pkgbase", "linux-omarchy\n")
        self.write("usr/lib/modules/7.3-t2/pkgbase", "linux-t2\n")
        self.ctx.user_configuration["kernels"] = ["linux-t2"]
        with mock.patch.object(phases, "_drop_initramfs_modules_the_kernel_lacks"):
            phases.finalize_systemd_boot(self.ctx)
        install_cmd = next(c for c in self.commands if "omarchy-boot-switch" in c)
        self.assertIn("--prefer", install_cmd)
        self.assertEqual(install_cmd[install_cmd.index("--prefer") + 1], "linux-t2")

    def _seed_prebuilt_splash_uki(self):
        import hashlib

        self.write("etc/snapper/configs/root", "")
        self.write("etc/kernel/cmdline", CMDLINE + "\n")
        self.write("usr/bin/omarchy-boot-switch", "#!/bin/bash\n# supports --initramfs\n")
        self.write("usr/lib/modules/7.3-omarchy/pkgbase", "linux-omarchy\n")
        self.write("usr/lib/modules/7.3-omarchy/modules.dep", "")
        mk_conf = b"HOOKS=(base udev omarchy-splash)\n"
        self.write("etc/mkinitcpio.conf", mk_conf)
        digest = hashlib.sha256(mk_conf).hexdigest()
        self.write("var/lib/omarchy-iso/prebuilt-uki.efi", uki(CMDLINE.encode()))
        self.write("var/lib/omarchy-iso/prebuilt-uki.kernel", "linux-omarchy\n")
        self.write("var/lib/omarchy-iso/prebuilt-uki.kver", "7.3-omarchy\n")
        self.write("var/lib/omarchy-iso/prebuilt-uki.keymap", "\n")
        self.write("var/lib/omarchy-iso/prebuilt-uki.modules", "")
        self.write("var/lib/omarchy-iso/prebuilt-uki.dropins", f"{digest}  mkinitcpio.conf\n")
        self.write("var/lib/omarchy-iso/prebuilt-uki.splash", "")

    def test_systemd_boot_reuses_prebuilt_splash_initrd_and_cleans_up(self):
        self._seed_prebuilt_splash_uki()
        seen_initramfs = []

        def capture_install(command, **_kwargs):
            self.commands.append(list(command))
            if "--initramfs" in command:
                arg = command[command.index("--initramfs") + 1]
                pkg, _, chroot_path = arg.partition("=")
                host_file = self.root / chroot_path.lstrip("/")
                seen_initramfs.append((pkg, chroot_path, host_file.read_bytes()))
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        with mock.patch.object(phases, "_drop_initramfs_modules_the_kernel_lacks"), \
                mock.patch.object(phases.subprocess, "run", capture_install):
            phases.finalize_systemd_boot(self.ctx)

        self.assertEqual(len(seen_initramfs), 1)
        pkg, chroot_path, data = seen_initramfs[0]
        self.assertEqual(pkg, "linux-omarchy")
        # Must live on an unshadowed target path (arch-chroot mounts tmpfs on /tmp).
        self.assertTrue(chroot_path.startswith("/var/lib/omarchy-iso/.prebuilt-initramfs-"))
        self.assertEqual(data, b"INITRD-BYTES-16b")
        # Staged temp file must be removed after omarchy-boot-switch returns.
        self.assertFalse((self.root / chroot_path.lstrip("/")).exists())

    def test_systemd_boot_rebuilds_when_prebuilt_initrd_is_ineligible(self):
        cases = (
            ("added_early_modules", lambda: self.write("etc/mkinitcpio.conf.d/nvidia.conf", "MODULES+=(nvidia)\n")),
            ("changed_mkinitcpio_conf", lambda: self.write("etc/mkinitcpio.conf", "HOOKS=(base udev resume)\n")),
            ("legacy_non_splash_uki", lambda: (self.root / "var/lib/omarchy-iso/prebuilt-uki.splash").unlink()),
            ("provisioning_key", lambda: self.write("etc/mkinitcpio.conf.d/99-key.conf", "FILES+=(/etc/omarchy/provisioning.key)\n")),
            ("older_boot_switch", lambda: self.write("usr/bin/omarchy-boot-switch", "#!/bin/bash\n# old\n")),
            ("kernel_release_changed", lambda: self.write("var/lib/omarchy-iso/prebuilt-uki.kver", "7.2-omarchy\n")),
            ("missing_kver_record", lambda: (self.root / "var/lib/omarchy-iso/prebuilt-uki.kver").unlink()),
            ("ambiguous_kernel_releases", lambda: (
                self.write("usr/lib/modules/7.4-omarchy/pkgbase", "linux-omarchy\n"),
                self.write("usr/lib/modules/7.4-omarchy/modules.dep", ""),
            )),
            ("non_us_keymap", lambda: self.write("etc/vconsole.conf", "KEYMAP=de\n")),
        )
        for label, mutate in cases:
            with self.subTest(case=label):
                self.setUp()
                self._seed_prebuilt_splash_uki()
                mutate()
                with mock.patch.object(phases, "_drop_initramfs_modules_the_kernel_lacks"):
                    phases.finalize_systemd_boot(self.ctx)
                install_cmd = next(c for c in self.commands if "omarchy-boot-switch" in c)
                self.assertNotIn("--initramfs", install_cmd)
                stage_dir = self.root / "var/lib/omarchy-iso"
                self.assertEqual(list(stage_dir.glob(".prebuilt-initramfs-*")), [])

    def test_systemd_boot_rebuilds_when_esp_is_tight_or_module_metadata_is_unreadable(self):
        self._seed_prebuilt_splash_uki()
        (self.root / "boot").mkdir(parents=True, exist_ok=True)
        tight = types.SimpleNamespace(total=64 << 20, used=56 << 20, free=8 << 20)
        with mock.patch.object(phases, "_drop_initramfs_modules_the_kernel_lacks"), \
                mock.patch.object(phases.shutil, "disk_usage", return_value=tight):
            phases.finalize_systemd_boot(self.ctx)
        install_cmd = next(c for c in self.commands if "omarchy-boot-switch" in c)
        self.assertNotIn("--initramfs", install_cmd)

        self.setUp()
        self._seed_prebuilt_splash_uki()
        with mock.patch.object(phases, "_drop_initramfs_modules_the_kernel_lacks"), \
                mock.patch.object(phases, "_prebuilt_module_lines", side_effect=OSError("I/O error")):
            phases.finalize_systemd_boot(self.ctx)
        install_cmd = next(c for c in self.commands if "omarchy-boot-switch" in c)
        self.assertNotIn("--initramfs", install_cmd)


if __name__ == "__main__":
    unittest.main()
