"""UEFI x86_64 installs boot through systemd-boot.

x86_64 ISOs bake omarchy-boot-systemd into the root image so UEFI installs skip
pacman, while BIOS, Intel Mac, protected-mode, and explicit Limine installs swap
it back to omarchy-boot from the offline mirror. Limine-baked ISOs (aarch64 and
older channels) swap omarchy-boot for omarchy-boot-systemd on UEFI. Setup puts
systemd-boot on the ESP with an "Omarchy Boot" entry, writes the cmdline where
systemd-boot's boot images read it, and has omarchy-boot-switch install build
those images at the end. validate_boot checks what the firmware will find.
Tested against a synthesised target and ESP, with pacman, arch-chroot and
efibootmgr recorded instead of run.
"""

import hashlib
import shutil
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
LUKS = "1e2d3c4b-5a69-4788-9a0b-c1d2e3f4a5b6"
SPLIT_CMDLINE = f"cryptdevice=UUID={LUKS}:omarchy_root:allow-discards root=/dev/mapper/omarchy_root zswap.enabled=0 rootflags=subvol=@ rw rootfstype=btrfs"
WINDOWS_GUID = "0a1b2c3d-4e5f-4061-8728-394a5b6c7d8e"
XBOOTLDR_GUID = "55555555-0000-0000-0000-00000000000b"


def device_path(guid, *paths):
    """A device path as efibootmgr 18 --verbose prints its bytes under an entry."""
    import struct
    import uuid as uuid_module
    hd = struct.pack("<BBHIQQ", 4, 1, 42, 1, 2048, 204800) + uuid_module.UUID(guid).bytes_le + bytes([2, 2])
    nodes = [hd]
    for path in paths:
        name = (path + "\0").encode("utf-16-le")
        nodes.append(struct.pack("<BBH", 4, 4, 4 + len(name)) + name)
    nodes.append(bytes([0x7F, 0xFF, 4, 0]))
    return " / ".join(" ".join(f"{b:02x}" for b in node) for node in nodes)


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

    def test_free_space_installs_get_systemd_boot_from_windows_esp(self):
        self.ctx.is_protected = True
        self.ctx.omarchy_install["free_space_plan"] = {"disk": "/dev/vda"}
        self.ctx.state["windows_esp"] = "/dev/vda1"
        self.assertEqual(phases._boot_loader(self.ctx), "systemd-boot")

    def test_only_a_runtime_that_knows_the_xbootldr_layout_boots_from_windows_esp(self):
        self.ctx.is_protected = True
        self.ctx.omarchy_install["free_space_plan"] = {"disk": "/dev/vda"}
        efi = {"entries": {
            "0000": f"Windows Boot Manager\tHD(1,GPT,{WINDOWS_GUID},0x800,0x32000)/\\EFI\\Microsoft\\Boot\\bootmgfw.efi",
            "0001": "Windows Boot Manager\tHD(4,GPT,77777777-0000-0000-0000-000000000004,0x800,0x32000)/\\EFI\\Other\\boot.efi",
            "0002": "Windows Boot Manager (old)\tHD(2,GPT,88888888-0000-0000-0000-000000000002,0x800,0x32000)/\\EFI\\Microsoft\\Boot\\bootmgfw.efi",
            "0003": "Windows Boot Manager\tHD(3,GPT,99999999-0000-0000-0000-000000000003,0x800,0x32000)/File(\\EFI\\Microsoft\\Boot\\bootmgfw.efi)",
            # Switched off, or out of BootOrder: firmware never starts them.
            "0004": "Windows Boot Manager\tHD(4,GPT,44444444-0000-0000-0000-000000000004,0x800,0x32000)/\\EFI\\Microsoft\\Boot\\bootmgfw.efi",
            "0005": "Windows Boot Manager\tHD(5,GPT,55555555-0000-0000-0000-000000000005,0x800,0x32000)/\\EFI\\Microsoft\\Boot\\bootmgfw.efi",
            # Optional data printed straight after the path; the bytes say where it ends.
            "0006": "Windows Boot Manager\tHD(6,GPT,66666666-0000-0000-0000-000000000006,0x800,0x32000)/\\EFI\\Microsoft\\Boot\\bootmgfw.efi57494e444f5753",
        }, "order": ["0000", "0003", "0004", "0006"], "inactive": {"0004"},
           "device_paths": {"0006": device_path("66666666-0000-0000-0000-000000000006", "\\EFI\\Microsoft\\Boot\\bootmgfw.efi")}}
        with mock.patch.object(phases, "boot_beside_windows") as beside, \
                mock.patch.object(phases, "_read_efibootmgr", return_value=efi):
            phases._boot_beside_windows(self.ctx)
            beside.assert_not_called()
            self.write("usr/bin/omarchy-boot-partitions", "#!/bin/bash\n")
            phases.os.environ["OMARCHY_ISO_BOOT_LOADER"] = "limine"
            phases._boot_beside_windows(self.ctx)
            beside.assert_not_called()
            del phases.os.environ["OMARCHY_ISO_BOOT_LOADER"]
            phases._boot_beside_windows(self.ctx)
            # Only the ESPs Windows Boot Manager starts bootmgfw.efi from.
            beside.assert_called_once_with(self.ctx, {WINDOWS_GUID, "99999999-0000-0000-0000-000000000003",
                                                      "66666666-0000-0000-0000-000000000006"})
            # Once the loader is decided, nothing moves under it.
            self.ctx.state["boot_loader"] = "limine"
            phases._boot_beside_windows(self.ctx)
            beside.assert_called_once()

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

    def test_baked_systemd_boot_in_root_image_skips_pacman_on_uefi_and_swaps_to_limine_when_needed(self):
        # Root image already carries omarchy-boot-systemd and the offline mirror
        # carries omarchy-boot instead of omarchy-boot-systemd.
        (self.mirror / "omarchy-boot-systemd-1-1-x86_64.pkg.tar.zst").unlink()
        self.write("var/lib/pacman/local/omarchy-boot-systemd-4.6.0-1/desc", "%NAME%\nomarchy-boot-systemd\n")
        self.assertEqual(phases._boot_loader(self.ctx), "systemd-boot")

        phases._install_systemd_boot_stack(self.ctx)
        self.assertEqual(self.commands, [])

        # On a Limine install (BIOS, Intel Mac, or explicit override), swap back
        # from omarchy-boot-systemd to omarchy-boot.
        phases._install_limine_boot_stack(self.ctx)
        self.assertEqual(len(self.commands), 1)
        swap = self.commands[0]
        self.assertEqual(swap[:3], ["pacman", "--root", str(self.root)])
        self.assertIn("--ask=4", swap)
        self.assertIn("--hookdir", swap)
        self.assertEqual(swap[-2:], ["-S", "omarchy-boot"])

    def test_install_limine_boot_stack_is_a_noop_when_root_image_already_has_limine(self):
        phases._install_limine_boot_stack(self.ctx)
        self.assertEqual(self.commands, [])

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

    def beside_windows(self):
        """What _boot_beside_windows leaves for the rest of the install."""
        self.ctx.is_protected = True
        self.ctx.omarchy_install["free_space_plan"] = {"disk": "/dev/vda"}
        self.ctx.omarchy_install["boot"] = {"esp_mount": "/efi", "xbootldr_mount": "/boot", "enable_fallback": False}
        self.ctx.omarchy_install["storage"].update(esp_device="/dev/vda1", xbootldr_device="/dev/vda5", luks_uuid=LUKS,
                                                   root_mapper="/dev/mapper/omarchy_root")
        self.ctx.state["windows_esp"] = "/dev/vda1"
        self.ctx.state["windows_esp_mount"] = {"device": "/dev/vda1", "partuuid": WINDOWS_GUID, "mount": str(self.root / "efi")}
        (self.root / "etc").mkdir(parents=True, exist_ok=True)

    def finalize_beside_windows(self, firmware, prebuilt=False):
        self.beside_windows()
        self.write("etc/machine-id", MACHINE_ID + "\n")
        self.write("etc/snapper/configs/root", "")
        self.write("etc/kernel/cmdline", SPLIT_CMDLINE + "\n")
        self.write("usr/lib/modules/7.3-omarchy/pkgbase", "linux-omarchy\n")
        self.write("usr/lib/systemd/boot/efi/systemd-bootx64.efi", "loader")
        with mock.patch.object(phases.subprocess, "run", firmware.run):
            phases._install_limine_efi(self.ctx, esp_mount="/efi", disk=Path("/dev/vda"), part=1)
            with mock.patch.object(phases, "_drop_initramfs_modules_the_kernel_lacks"), \
                    mock.patch.object(phases, "_prebuilt_initramfs_for_systemd_boot",
                                      wraps=phases._prebuilt_initramfs_for_systemd_boot if prebuilt else (lambda _ctx: None)):
                phases.finalize_systemd_boot(self.ctx)

    def test_beside_windows_the_install_names_both_partitions_to_the_boot_tooling(self):
        firmware = FakeFirmware(self)
        self.finalize_beside_windows(firmware)
        self.assertIn(
            ["arch-chroot", str(self.root), "env", "OMARCHY_BOOT_ESP=/efi", "OMARCHY_BOOT_XBOOTLDR=/boot",
             "omarchy-boot-switch", "install", "--no-efi-register"],
            firmware.commands,
        )
        self.assertEqual(phases._with_boot_store(self.ctx, ["true"])[:3],
                         ["env", "OMARCHY_BOOT_ESP=/efi", "OMARCHY_BOOT_XBOOTLDR=/boot"])

    def test_beside_windows_the_firmware_changes_only_after_the_boot_files_are_written(self):
        firmware = FakeFirmware(self)
        self.finalize_beside_windows(firmware)
        index = {name: next(i for i, c in enumerate(firmware.commands) if match(c))
                 for name, match in {
                     "rw": lambda c: c[:3] == ["mount", "-o", "remount,rw"],
                     "install": lambda c: "omarchy-boot-switch" in c,
                     "sync_esp": lambda c: c == ["sync", "-f", str(self.root / "efi")],
                     "sync_boot": lambda c: c == ["sync", "-f", str(self.root / "boot")],
                     "create": lambda c: c[:2] == ["efibootmgr", "--create"],
                 }.items()}
        self.assertLess(index["rw"], index["install"])
        self.assertLess(index["install"], index["sync_esp"])
        self.assertLess(index["sync_esp"], index["create"])
        self.assertLess(index["sync_boot"], index["create"])
        # Windows' ESP stays writable after publication so OEM setup hooks can update loader.conf.
        self.assertFalse(any(c[:3] == ["mount", "-o", "remount,ro"] for c in firmware.commands))
        self.assertFalse((self.root / "efi/EFI/BOOT").exists(), "no fallback loader on Windows' ESP")
        omarchy = next(n for n, (label, _) in firmware.entries.items() if label == "Omarchy Boot")
        self.assertEqual(firmware.order, [omarchy, "0000", "0001"], "Omarchy Boot first, Windows Boot Manager kept")
        self.assertEqual(firmware.boot_next, omarchy)
        self.assertEqual(self.ctx.state["firmware_before"]["order"], ["0000", "0001"])

    def test_beside_windows_missing_boot_files_stop_the_install_before_the_firmware_changes(self):
        firmware = FakeFirmware(self, writes=False)
        with self.assertRaisesRegex(RuntimeError, "no systemd-boot and loader.conf"):
            self.finalize_beside_windows(firmware)
        self.assertFalse(any(c[:2] == ["efibootmgr", "--create"] for c in firmware.commands))
        self.assertEqual(firmware.order, ["0000", "0001"])

    def test_beside_windows_an_omarchy_entry_not_first_in_bootorder_stops_the_install(self):
        for label, order_on_create, initial_order in (
            ("left out of BootOrder", False, ["0000", "0001"]),
            ("stuck behind Windows", False, ["0000", "0002", "0001"]),
        ):
            with self.subTest(label=label):
                self.setUp()
                firmware = FakeFirmware(self)
                firmware.order = list(initial_order)
                firmware.order_on_create = order_on_create
                firmware.refuse_bootorder = True
                with self.assertRaisesRegex(RuntimeError, "active Omarchy Boot entry first in BootOrder"):
                    self.finalize_beside_windows(firmware)
                self.assertIn("firmware_before", self.ctx.state, "the rollback knows what to put back")

    def test_beside_windows_a_windows_entry_that_changes_stops_the_install(self):
        firmware = FakeFirmware(self)
        firmware.on_create = lambda: firmware.entries.__setitem__(
            "0000", ("Windows Boot Manager", "HD(2,GPT,77777777-0000-0000-0000-000000000007,0x800,0x32000)/\\EFI\\Microsoft\\Boot\\bootmgfw.efi"))
        with self.assertRaisesRegex(RuntimeError, "changed Windows Boot Manager's entries"):
            self.finalize_beside_windows(firmware)

    def test_beside_windows_a_boot_partition_mounted_from_elsewhere_stops_the_install_before_the_firmware(self):
        firmware = FakeFirmware(self)
        firmware.boot_source = "/dev/vda2"
        with self.assertRaisesRegex(RuntimeError, "boot is mounted from /dev/vda2"):
            self.finalize_beside_windows(firmware)
        self.assertFalse(any(c[:2] == ["efibootmgr", "--create"] for c in firmware.commands))

    def test_beside_windows_a_boot_image_for_another_root_stops_the_install_before_the_firmware(self):
        firmware = FakeFirmware(self)
        firmware.cmdline = SPLIT_CMDLINE.replace(LUKS, "00000000-dead-beef-0000-000000000000")
        with self.assertRaisesRegex(RuntimeError, "doesn't unlock LUKS"):
            self.finalize_beside_windows(firmware)
        self.assertFalse(any(c[:2] == ["efibootmgr", "--create"] for c in firmware.commands))

    def test_beside_windows_no_boot_option_that_was_there_is_deleted(self):
        firmware = FakeFirmware(self)
        # A stale and a duplicate Omarchy Boot, as earlier installs leave them.
        omarchy = f"HD(1,GPT,{WINDOWS_GUID},0x800,0x32000)/\\EFI\\systemd\\systemd-bootx64.efi"
        firmware.entries.update({"0007": ("Omarchy Boot", omarchy), "0008": ("Omarchy Boot", omarchy),
                                 "0009": ("Omarchy Boot", "HD(9,GPT,99999999-0000-0000-0000-000000000009,0x800,0x32000)/\\EFI\\systemd\\systemd-bootx64.efi")})
        self.finalize_beside_windows(firmware)
        self.assertTrue({"0000", "0001", "0007", "0008", "0009"} <= set(firmware.entries))
        self.assertFalse(any("--delete-bootnum" in c for c in firmware.commands))

    def test_beside_windows_a_switched_off_windows_option_that_changes_stops_the_install(self):
        firmware = FakeFirmware(self)
        firmware.entries["0002"] = ("Windows Boot Manager", "HD(2,GPT,22222222-0000-0000-0000-000000000002,0x800,0x32000)/\\EFI\\Microsoft\\Boot\\bootmgfw.efi")
        firmware.inactive.add("0002")
        firmware.on_create = lambda: firmware.inactive.discard("0002")
        with self.assertRaisesRegex(RuntimeError, "Boot0002 isn't the Windows Boot Manager option it was"):
            self.finalize_beside_windows(firmware)

    def test_a_rollback_deletes_only_the_entry_it_created_and_restores_bootorder_exactly(self):
        firmware = FakeFirmware(self)
        firmware.boot_next = "0001"
        before = {"entries": dict(firmware.entries), "order": list(firmware.order)}
        self.finalize_beside_windows(firmware)
        created = self.ctx.state["firmware_before"]["created"]
        self.assertIn(created, firmware.entries)
        # Another Omarchy Boot appears that this install didn't create.
        firmware.entries["000F"] = firmware.entries[created]
        errors = []
        with mock.patch.object(phases.subprocess, "run", firmware.run), mock.patch.object(phases, "error", errors.append):
            phases.restore_firmware(self.ctx)
        self.assertNotIn(created, firmware.entries)
        self.assertIn("000F", firmware.entries)
        self.assertEqual(firmware.order, before["order"])
        self.assertEqual(firmware.boot_next, "0001")
        self.assertEqual(errors, [])

    def test_a_rollback_reports_a_boot_option_that_went_missing_instead_of_hiding_it(self):
        firmware = FakeFirmware(self)
        self.finalize_beside_windows(firmware)
        del firmware.entries["0001"]
        errors = []
        with mock.patch.object(phases.subprocess, "run", firmware.run), mock.patch.object(phases, "error", errors.append):
            phases.restore_firmware(self.ctx)
        self.assertEqual(firmware.order, ["0000", "0001"], "BootOrder goes back exactly, unfiltered")
        self.assertTrue(errors and "Boot0001 is gone" in errors[0], errors)

    def test_an_entry_created_but_left_out_of_bootorder_is_known_and_taken_back(self):
        firmware = FakeFirmware(self)
        firmware.create_fails_after_write = True
        with self.assertRaisesRegex(RuntimeError, "active Omarchy Boot entry first in BootOrder"):
            self.finalize_beside_windows(firmware)
        created = self.ctx.state["firmware_before"]["created"]
        self.assertEqual(created, "0002", "the first free number, chosen before efibootmgr ran")
        self.assertIn(created, firmware.entries)
        errors = []
        with mock.patch.object(phases.subprocess, "run", firmware.run), mock.patch.object(phases, "error", errors.append):
            phases.restore_firmware(self.ctx)
        self.assertNotIn(created, firmware.entries)
        self.assertEqual(firmware.order, ["0000", "0001"])
        self.assertEqual(errors, [])

    def test_load_option_target_handles_malformed_dp_and_split_or_unprefixed_paths(self):
        state = {
            "entries": {
                "0001": f"Windows Boot Manager\tHD(1,GPT,{WINDOWS_GUID},0x800,0x32000)/\\EFI\\Microsoft\\Boot\\bootmgfw.efi",
                "0002": "Windows Boot Manager\tHD(2,GPT,22222222-0000-0000-0000-000000000002,0x800,0x32000)/File(EFI\\Microsoft\\Boot\\bootmgfw.efi)",
                "0003": "Windows Boot Manager\tHD(3,GPT,33333333-0000-0000-0000-000000000003,0x800,0x32000)/\\EFI\\Microsoft\\Boot\\bootmgfw.efi",
            },
            "order": ["0001", "0002", "0003"],
            "device_paths": {
                "0001": "04 01 ZZZ",  # malformed hex falls back to text parsing
                "0002": device_path("22222222-0000-0000-0000-000000000002", "EFI\\Microsoft", "Boot\\bootmgfw.efi"),
                "0003": device_path("33333333-0000-0000-0000-000000000003", "EFI\\Microsoft\\Boot\\bootmgfw.efi"),
            },
        }
        self.assertEqual(
            phases._windows_boot_manager_guids(state),
            {WINDOWS_GUID, "22222222-0000-0000-0000-000000000002", "33333333-0000-0000-0000-000000000003"},
        )

    def test_a_firmware_reassigned_bootnum_is_tracked_and_removed_on_rollback(self):
        firmware = FakeFirmware(self)
        firmware.force_bootnum = "000A"
        self.finalize_beside_windows(firmware)
        self.assertEqual(self.ctx.state["firmware_before"]["created"], "000A")
        self.assertIn("000A", firmware.entries)
        errors = []
        with mock.patch.object(phases.subprocess, "run", firmware.run), mock.patch.object(phases, "error", errors.append):
            phases.restore_firmware(self.ctx)
        self.assertNotIn("000A", firmware.entries)
        self.assertEqual(firmware.order, ["0000", "0001"])
        self.assertEqual(errors, [])

    def test_a_bootnext_that_cant_go_back_is_reported_exactly(self):
        firmware = FakeFirmware(self)
        firmware.entries["0005"] = ("USB stick", "PciRoot(0x0)/Pci(0x14,0x0)/USB(2,0)")
        firmware.boot_next = "0005"
        self.finalize_beside_windows(firmware)
        del firmware.entries["0005"]
        errors = []
        with mock.patch.object(phases.subprocess, "run", firmware.run), mock.patch.object(phases, "error", errors.append):
            phases.restore_firmware(self.ctx)
        self.assertTrue(errors and "refused BootNext 0005" in errors[0] and "BootNext is" in errors[0], errors)

    def test_a_rollback_restores_bootnext_before_deleting_its_entry_and_restoring_bootorder(self):
        firmware = FakeFirmware(self)
        firmware.boot_next = "0001"
        self.finalize_beside_windows(firmware)
        created = self.ctx.state["firmware_before"]["created"]
        start = len(firmware.commands)
        with mock.patch.object(phases.subprocess, "run", firmware.run):
            phases.restore_firmware(self.ctx)
        rollback = firmware.commands[start:]
        index = {name: next(i for i, c in enumerate(rollback) if match(c)) for name, match in {
            "next": lambda c: c[:2] == ["efibootmgr", "--bootnext"],
            "delete": lambda c: c[:1] == ["efibootmgr"] and "--delete-bootnum" in c and created in c,
            "order": lambda c: c[:2] == ["efibootmgr", "--bootorder"],
        }.items()}
        self.assertLess(index["next"], index["delete"])
        self.assertLess(index["delete"], index["order"])
        self.assertEqual((firmware.order, firmware.boot_next), (["0000", "0001"], "0001"))

    def test_a_rollback_with_no_bootnext_before_clears_its_own_through_efibootmgr(self):
        firmware = FakeFirmware(self)
        self.finalize_beside_windows(firmware)
        created = self.ctx.state["firmware_before"]["created"]
        self.assertEqual(firmware.boot_next, created)
        start = len(firmware.commands)
        errors = []
        with mock.patch.object(phases.subprocess, "run", firmware.run), mock.patch.object(phases, "error", errors.append):
            phases.restore_firmware(self.ctx)
        rollback = firmware.commands[start:]
        clear = next(i for i, c in enumerate(rollback) if c[:2] == ["efibootmgr", "--delete-bootnext"])
        delete = next(i for i, c in enumerate(rollback) if "--delete-bootnum" in c and created in c)
        self.assertLess(clear, delete, "BootNext is cleared while the option it names still exists")
        self.assertEqual((firmware.order, firmware.boot_next), (["0000", "0001"], ""))
        self.assertEqual(errors, [])

    def test_a_dangling_bootnext_does_not_block_beside_windows_or_rollback(self):
        firmware = FakeFirmware(self)
        firmware.boot_next = "0009"
        self.finalize_beside_windows(firmware)
        errors = []
        with mock.patch.object(phases.subprocess, "run", firmware.run), mock.patch.object(phases, "error", errors.append):
            phases.restore_firmware(self.ctx)
        self.assertEqual(firmware.order, ["0000", "0001"])
        self.assertEqual(firmware.boot_next, "")
        self.assertEqual(errors, [])

    def test_bootnext_falls_back_to_efivars_when_efibootmgr_cannot_clear_it(self):
        firmware = FakeFirmware(self)
        self.finalize_beside_windows(firmware)
        created = self.ctx.state["firmware_before"]["created"]
        del firmware.entries[created]
        firmware.order.remove(created)
        errors = []
        with mock.patch.object(phases.subprocess, "run", firmware.run), mock.patch.object(phases, "error", errors.append):
            phases.restore_firmware(self.ctx)
        self.assertEqual(firmware.boot_next, "")
        self.assertEqual(errors, [])

    def test_a_late_failure_puts_the_firmware_and_windows_esp_back(self):
        # Windows' ESP as it was before the install.
        self.write("efi/EFI/Microsoft/Boot/bootmgfw.efi", "windows")
        firmware = FakeFirmware(self)
        firmware.boot_next = "0001"
        before = {"entries": dict(firmware.entries), "order": list(firmware.order)}
        self.finalize_beside_windows(firmware)
        self.assertNotEqual(firmware.order, before["order"])
        # Then something fails, after the firmware was pointed at the install.
        with mock.patch.object(phases.subprocess, "run", firmware.run), \
                mock.patch.object(phases, "rollback_free_space_parts"):
            phases.cleanup_protected_state(self.ctx)
        self.assertEqual(firmware.entries, before["entries"], "only the entry this run created goes")
        self.assertEqual(firmware.order, before["order"])
        self.assertEqual(firmware.boot_next, "0001")
        self.assertEqual(sorted(p.relative_to(self.root / "efi").as_posix() for p in (self.root / "efi").rglob("*")),
                         ["EFI", "EFI/Microsoft", "EFI/Microsoft/Boot", "EFI/Microsoft/Boot/bootmgfw.efi"])
        self.assertNotIn("firmware_before", self.ctx.state)
        self.assertNotIn("windows_esp_written", self.ctx.state)

    def test_beside_windows_fstab_never_lets_fsck_repair_windows_esp(self):
        self.beside_windows()
        # Split layout uses PARTUUID for /efi and /boot; Windows' ESP does not need a FAT UUID.
        uuids = {"/dev/mapper/omarchy_root": "ROOT"}
        partuuids = {"/dev/vda1": WINDOWS_GUID, "/dev/vda5": XBOOTLDR_GUID}
        with mock.patch.object(phases, "_blkid_uuid", side_effect=uuids.__getitem__), \
                mock.patch.object(phases, "_partuuid", side_effect=lambda d: partuuids[d]):
            phases._write_pre_mounted_fstab(self.ctx)
            lines = [line.split() for line in (self.root / "etc/fstab").read_text().splitlines() if "UUID=" in line]
            # Both FAT serials are the same; the GPT partition GUIDs aren't.
            self.assertIn([f"PARTUUID={WINDOWS_GUID}", "/efi", "vfat", "umask=0077", "0", "0"], lines)
            self.assertIn([f"PARTUUID={XBOOTLDR_GUID}", "/boot", "vfat", "umask=0077", "0", "2"], lines)
            partuuids["/dev/vda5"] = WINDOWS_GUID
            with self.assertRaisesRegex(RuntimeError, "same partition"):
                phases._write_pre_mounted_fstab(self.ctx)
            partuuids["/dev/vda5"] = XBOOTLDR_GUID
            mounts = {str(self.root / "efi"): "/dev/vda1", str(self.root / "boot"): "/dev/vda5"}
            partuuids["/dev/vda2"] = "bad"

            def lookup(command, **_kwargs):
                out = mounts.get(command[-1], "") if command[0] == "findmnt" else partuuids.get(command[-1], "")
                return types.SimpleNamespace(returncode=0, stdout=out + "\n", stderr="")

            self.write("etc/crypttab.initramfs", f"omarchy_root UUID={LUKS} none luks\n")
            with mock.patch.object(phases, "capture", lookup):
                phases._validate_pre_mounted_filesystems(self.ctx)
                mounts[str(self.root / "boot")] = "/dev/vda2"
                with self.assertRaisesRegex(RuntimeError, "/boot is mounted from /dev/vda2"):
                    phases._validate_pre_mounted_filesystems(self.ctx)
                mounts[str(self.root / "boot")] = "/dev/vda5"
                fstab = self.root / "etc/fstab"
                fstab.write_text(fstab.read_text().replace("umask=0077              0 0", "umask=0077              0 2"))
                with self.assertRaisesRegex(RuntimeError, f"not PARTUUID={WINDOWS_GUID}"):
                    phases._validate_pre_mounted_filesystems(self.ctx)
                fstab.write_text(fstab.read_text().replace("umask=0077              0 2", "umask=0077              0 0", 1)
                                 + "UUID=OTHER /boot vfat umask=0077 0 2\n")
                with self.assertRaisesRegex(RuntimeError, "2 rows for /boot"):
                    phases._validate_pre_mounted_filesystems(self.ctx)

    def test_beside_windows_validation_finds_the_loader_on_windows_esp_and_the_images_on_xbootldr(self):
        self.installed()
        self.beside_windows()
        image = self.root / f"boot/EFI/Linux/omarchy-{MACHINE_ID[:8]}-linux-omarchy-abc123.efi"
        image.write_bytes(uki(SPLIT_CMDLINE.encode()))
        (self.root / "boot/EFI/BOOT/BOOTX64.EFI").unlink()
        (self.root / "efi/EFI").mkdir(parents=True)
        (self.root / "boot/EFI/systemd").rename(self.root / "efi/EFI/systemd")
        (self.root / "boot/loader").rename(self.root / "efi/loader")
        self.write("efi/EFI/BOOT/BOOTX64.EFI", "windows")
        with mock.patch.object(phases, "_validate_pre_mounted_filesystems"):
            self.validate()
            for wrong in (SPLIT_CMDLINE.replace(LUKS, "00000000-dead-beef-0000-000000000000"),
                          SPLIT_CMDLINE.replace(":omarchy_root:", ":other_root:")):
                image.write_bytes(uki(wrong.encode()))
                with self.assertRaisesRegex(RuntimeError, "doesn't unlock LUKS"):
                    self.validate()
            image.write_bytes(uki(SPLIT_CMDLINE.encode()))
            stray = self.root / "efi/EFI/Linux" / image.name
            stray.parent.mkdir()
            image.rename(stray)
            with self.assertRaisesRegex(RuntimeError, "no boot image"):
                self.validate()
            shutil.copy(stray, image)
            with self.assertRaisesRegex(RuntimeError, "went onto Windows' ESP"):
                self.validate()


    def _seed_prebuilt_splash_uki(self):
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

    def test_beside_windows_the_prebuilt_initramfs_goes_in_inside_the_publication_window(self):
        self._seed_prebuilt_splash_uki()
        (self.root / "boot").mkdir(parents=True, exist_ok=True)
        firmware = FakeFirmware(self)
        roomy = types.SimpleNamespace(total=2 << 30, used=0, free=2 << 30)
        with mock.patch.object(phases.shutil, "disk_usage", return_value=roomy):
            self.finalize_beside_windows(firmware, prebuilt=True)
        install = next(i for i, c in enumerate(firmware.commands) if "omarchy-boot-switch" in c)
        self.assertIn("--initramfs", firmware.commands[install])
        rw = next(i for i, c in enumerate(firmware.commands) if c[:3] == ["mount", "-o", "remount,rw"])
        create = next(i for i, c in enumerate(firmware.commands) if c[:2] == ["efibootmgr", "--create"])
        self.assertLess(rw, install)
        self.assertLess(install, create)
        self.assertEqual(list((self.root / "var/lib/omarchy-iso").glob(".prebuilt-initramfs-*")), [])

    def test_beside_windows_the_prebuilt_space_check_is_the_xbootldr_partition_s(self):
        self._seed_prebuilt_splash_uki()
        self.beside_windows()
        (self.root / "efi").mkdir(parents=True, exist_ok=True)
        (self.root / "boot").mkdir(parents=True, exist_ok=True)
        checked = []
        roomy = types.SimpleNamespace(total=2 << 30, used=0, free=2 << 30)
        with mock.patch.object(phases.shutil, "disk_usage", side_effect=lambda path: checked.append(Path(path)) or roomy):
            self.assertIsNotNone(phases._prebuilt_initramfs_for_systemd_boot(self.ctx))
        self.assertEqual(checked, [self.root / "boot"])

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
            ("added_modprobe_blacklist", lambda: self.write("usr/lib/modprobe.d/broadcom-wl-dkms.conf", "blacklist bcma\n")),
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


class FakeFirmware:
    """NVRAM as efibootmgr shows it, starting with Windows Boot Manager and a
    USB entry, plus the rest of what finalize_systemd_boot runs: the install
    writes the boot files (unless told not to) and every command is recorded."""

    def __init__(self, test, writes=True):
        self.test, self.writes = test, writes
        self.entries = {
            "0000": ("Windows Boot Manager", f"HD(1,GPT,{WINDOWS_GUID},0x800,0x32000)/\\EFI\\Microsoft\\Boot\\bootmgfw.efi"),
            "0001": ("UEFI USB", "PciRoot(0x0)/Pci(0x14,0x0)/USB(1,0)"),
        }
        self.order = ["0000", "0001"]
        self.boot_next = ""
        self.commands = []
        self.order_on_create = True
        self.create_fails_after_write = False
        self.refuse_bootorder = False
        self.inactive = set()
        self.cmdline = SPLIT_CMDLINE
        self.on_create = lambda: None
        self.boot_source = "/dev/vda5"
        self.force_bootnum = None

    def listing(self):
        lines = [f"BootCurrent: 0000"] + ([f"BootNext: {self.boot_next}"] if self.boot_next else [])
        lines.append("BootOrder: " + ",".join(self.order))
        lines += [f"Boot{num}{' ' if num in self.inactive else '*'} {label}\t{path}" for num, (label, path) in sorted(self.entries.items())]
        return "\n".join(lines) + "\n"

    def run(self, command, **_kwargs):
        command = list(command)
        self.commands.append(command)
        out = ""
        if command[0] == "efibootmgr":
            args = command[1:]
            if args[:1] == ["--create"]:
                opts = dict(zip(args[1::2], args[2::2]))
                num = self.force_bootnum or opts.get("--bootnum") or f"{max(int(n, 16) for n in self.entries) + 1:04X}"
                self.entries[num] = (opts["--label"], f"HD(1,GPT,{WINDOWS_GUID},0x800,0x32000)/{opts['--loader']}")
                if self.create_fails_after_write:
                    # efibootmgr 18 writes Boot#### before BootOrder, and can fail between.
                    return types.SimpleNamespace(returncode=1, stdout="", stderr="Could not prepare boot order")
                if self.order_on_create:
                    self.order.insert(0, num)
                self.on_create()
                out = self.listing()
            elif args[:1] == ["--bootorder"]:
                if self.refuse_bootorder:
                    return types.SimpleNamespace(returncode=1, stdout="", stderr="refused")
                self.order = args[1].split(",")
            elif args[:1] == ["--bootnext"]:
                if args[1] not in self.entries:
                    return types.SimpleNamespace(returncode=1, stdout="", stderr=f"Boot{args[1]} does not exist")
                self.boot_next = args[1]
            elif args[:1] == ["--delete-bootnext"]:
                # As efibootmgr 18 does, with BootNext naming an option that's gone.
                if self.boot_next not in self.entries:
                    return types.SimpleNamespace(returncode=1, stdout="", stderr="Could not delete BootNext")
                self.boot_next = ""
            elif args[:1] == ["--delete-bootorder"]:
                self.order = []
            elif "--delete-bootnum" in args:
                num = args[args.index("--bootnum") + 1]
                self.entries.pop(num, None)
                self.order = [n for n in self.order if n != num]
            else:
                out = self.listing()
        elif command[0] == "rm" and command[-1].endswith(f"BootNext-{phases.EFI_GLOBAL_VARIABLE}"):
            self.boot_next = ""
        elif command[:2] == ["lsblk", "-nlo"]:
            out = f"1 {WINDOWS_GUID}\n5 55555555-0000-0000-0000-000000000005\n"
        elif command[:2] == ["findmnt", "-no"]:
            out = {"efi": "/dev/vda1", "boot": self.boot_source}.get(Path(command[-1]).name, "")
        elif command[:2] == ["lsblk", "-dno"]:
            out = {"/dev/vda1": WINDOWS_GUID, "/dev/vda5": XBOOTLDR_GUID}.get(command[-1], "")
        elif "omarchy-boot-switch" in command and self.writes:
            self.test.write("efi/EFI/systemd/systemd-bootx64.efi", "systemd-boot")
            self.test.write("efi/loader/loader.conf", "timeout 0\n")
            self.test.write(f"boot/EFI/Linux/omarchy-{MACHINE_ID[:8]}-linux-omarchy-abc123.efi", uki(self.cmdline.encode()))
        return types.SimpleNamespace(returncode=0, stdout=out, stderr="")


if __name__ == "__main__":
    unittest.main()
