import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "configs/airootfs/usr/share/omarchy-iso/shared-esp.py"
CONFIGURATOR = ROOT / "configs/airootfs/root/configurator"

spec = importlib.util.spec_from_file_location("shared_esp", SCRIPT)
shared_esp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(shared_esp)


def _touch(base, rel):
    path = base / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b"MZ")


class TestFindOtherOsLoaders(unittest.TestCase):
    def test_windows_and_linux_distros_detected(self):
        with tempfile.TemporaryDirectory() as td:
            esp = Path(td)
            _touch(esp, "EFI/Microsoft/Boot/bootmgfw.efi")
            _touch(esp, "EFI/FEDORA/SHIMX64.EFI")
            _touch(esp, "EFI/refind/refind_x64.efi")
            self.assertEqual(
                shared_esp.find_other_os_loaders(esp),
                ["Fedora", "Windows", "refind"],
            )

        with tempfile.TemporaryDirectory() as td:
            esp = Path(td)
            _touch(esp, "efi/ubuntu/grubx64.efi")
            self.assertEqual(shared_esp.find_other_os_loaders(esp), ["Ubuntu"])

    def test_pure_omarchy_and_firmware_dirs_ignored(self):
        with tempfile.TemporaryDirectory() as td:
            esp = Path(td)
            _touch(esp, "EFI/BOOT/BOOTX64.EFI")
            _touch(esp, "EFI/limine/limine_x64.efi")
            _touch(esp, "EFI/systemd/systemd-bootx64.efi")
            _touch(esp, "EFI/Linux/omarchy_linux-omarchy.efi")
            _touch(esp, "EFI/Linux/omarchy-abc123-linux-omarchy.efi")
            _touch(esp, "loader/entries/omarchy-abc123.conf")
            _touch(esp, "EFI/Dell/Bios/bios.efi")
            self.assertEqual(shared_esp.find_other_os_loaders(esp), [])

    def test_foreign_systemd_boot_uki_and_entry_detected(self):
        with tempfile.TemporaryDirectory() as td:
            esp = Path(td)
            _touch(esp, "EFI/Linux/arch-linux.efi")
            self.assertEqual(shared_esp.find_other_os_loaders(esp), ["another OS"])

        with tempfile.TemporaryDirectory() as td:
            esp = Path(td)
            _touch(esp, "loader/entries/arch.conf")
            self.assertEqual(shared_esp.find_other_os_loaders(esp), ["another OS"])

    def test_legacy_omarchy_limine_uki_ignored_only_when_in_omarchy_entry(self):
        omarchy_mid = "a1b2c3d4e5f60718293a4b5c6d7e8f90"
        other_mid = "0123456789abcdef0123456789abcdef"
        with tempfile.TemporaryDirectory() as td:
            esp = Path(td)
            _touch(esp, f"EFI/Linux/{omarchy_mid}_linux.efi")
            (esp / "limine.conf").write_text(
                f"/+Omarchy\n//linux\n  path: boot():/EFI/Linux/{omarchy_mid}_linux.efi\n"
            )
            self.assertEqual(shared_esp.find_other_os_loaders(esp), [])

        with tempfile.TemporaryDirectory() as td:
            esp = Path(td)
            _touch(esp, f"EFI/Linux/{omarchy_mid}_linux.efi")
            _touch(esp, f"EFI/Linux/{other_mid}_linux.efi")
            (esp / "limine.conf").write_text(
                f"/+Omarchy\n//linux\n  path: boot():/EFI/Linux/{omarchy_mid}_linux.efi\n"
                f"/+Arch Linux\n//linux\n  path: boot():/EFI/Linux/{other_mid}_linux.efi\n"
            )
            self.assertEqual(shared_esp.find_other_os_loaders(esp), ["another OS"])

    def test_symlinks_not_followed(self):
        with tempfile.TemporaryDirectory() as td:
            outside = Path(td) / "outside"
            _touch(outside, "evil.efi")
            esp = Path(td) / "esp"
            (esp / "EFI").mkdir(parents=True)
            (esp / "EFI/ubuntu").symlink_to(outside)
            self.assertEqual(shared_esp.find_other_os_loaders(esp), [])


class TestConfiguratorConfirmOverwrite(unittest.TestCase):
    def _run_confirm(self, probe_body, only_disk="false"):
        with tempfile.TemporaryDirectory() as td:
            probe = Path(td) / "probe.py"
            probe.write_text(probe_body)
            script = f"""
set -euo pipefail
source "{ROOT}/configs/airootfs/usr/share/omarchy-iso/i18n.sh"
i18n_load en
eval "$(awk '/^confirm_install\\(\\) \\{{/ , /^\\}}/' "{CONFIGURATOR}")"
eval "$(awk '/^shared_esp_warning\\(\\) \\{{/ , /^\\}}/' "{CONFIGURATOR}")"
eval "$(awk '/^confirm_disk_overwrite\\(\\) \\{{/ , /^\\}}/' "{CONFIGURATOR}")"
clear_logo() {{ :; }}
render_firmware_notice() {{ :; }}
get_disk_info() {{ echo "/dev/vda (20G)"; }}
say() {{ printf 'SAY:%s\\n' "$*"; }}
gum() {{ printf 'GUM:%s\\n' "$*"; return 1; }}
disk=/dev/vda
only_disk={only_disk}
SHARED_ESP_PROBE="{probe}"
confirm_disk_overwrite || true
"""
            res = subprocess.run(["bash", "-c", script], check=True, capture_output=True, text=True)
            return res.stdout

    def test_warns_and_defaults_to_no_when_shared_esp_found(self):
        out = self._run_confirm("print('/dev/vda1\\tWindows')\n")
        self.assertIn("SAY:--foreground 1 /dev/vda1 contains boot files for Windows.", out)
        self.assertIn("unbootable, even if they live on another drive.", out)
        self.assertIn("--default=false", out)

    def test_warns_and_defaults_to_no_when_probe_fails(self):
        out = self._run_confirm("import sys; sys.exit('mount failed')\n")
        self.assertIn("SAY:--foreground 1 Could not inspect an EFI partition on /dev/vda", out)
        self.assertIn("--default=false", out)

    def test_skips_probe_on_single_disk(self):
        out = self._run_confirm("import sys; sys.exit('must not run')\n", only_disk="true")
        self.assertNotIn("Could not inspect", out)
        self.assertNotIn("--default=false", out)

    def test_no_warning_and_default_yes_when_clean(self):
        out = self._run_confirm("")
        self.assertNotIn("contains boot files", out)
        self.assertNotIn("--default=false", out)


if __name__ == "__main__":
    unittest.main()
