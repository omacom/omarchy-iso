#!/usr/bin/python

"""When modprobe.d blacklist/install lines force a local initramfs rebuild."""

import sys
import tempfile
import types
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "configs/airootfs/usr/share/omarchy-iso"))
sys.modules.setdefault("orchestrator.archinstall_adapter", types.ModuleType("orchestrator.archinstall_adapter"))

from orchestrator import phases_impl  # noqa: E402


class PrebuiltUkiModprobeTest(unittest.TestCase):
    def target(self, *, recorded=None, initrd_mods=None, etc=None, usr=None, uki_name="prebuilt-uki.efi") -> tuple[Path, Path]:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        uki = root / "var/lib/omarchy-iso" / uki_name
        uki.parent.mkdir(parents=True)
        for directory, files in (("etc/modprobe.d", etc), ("usr/lib/modprobe.d", usr)):
            (root / directory).mkdir(parents=True)
            for name, text in (files or {}).items():
                (root / directory / name).write_text(text)
        if recorded is not None:
            record = uki.with_suffix(".modprobe")
            record.write_bytes(recorded) if isinstance(recorded, bytes) else record.write_text(recorded)
        if initrd_mods is not None:
            mods_file = uki.with_suffix(".initrd-mods")
            mods_file.write_bytes(initrd_mods) if isinstance(initrd_mods, bytes) else mods_file.write_text(initrd_mods)
        return root, uki

    def missing(self, **kwargs) -> list[str]:
        return phases_impl._prebuilt_uki_missing_blacklists(*self.target(**kwargs))

    def test_fast_path_ignores_options_recorded_blacklists_and_non_conf(self):
        root, uki = self.target(
            recorded="blacklist pcspkr\n",
            etc={
                "omarchy-toprow.conf": "options hid_apple fnmode=2\n",
                "nobeep.conf": "blacklist  pcspkr\n",
                ".hidden.conf": "blacklist bcma\n",
            },
            usr={"README": "blacklist nothing\n"},
        )
        (root / "etc/modprobe.d/masked.conf").symlink_to("/dev/null")
        (root / "etc/modprobe.d/dangling.conf").symlink_to("/nonexistent/mask")
        (root / "etc/modprobe.d/subdir.conf").mkdir()
        self.assertEqual(phases_impl._prebuilt_uki_missing_blacklists(root, uki), [])

    def test_added_install_override_and_missing_or_corrupt_record_rebuild(self):
        self.assertEqual(
            self.missing(recorded="", etc={"nouveau.conf": "install nouveau /bin/false\n"}),
            ["install nouveau /bin/false"],
        )
        self.assertEqual(self.missing(recorded=None, etc={"x.conf": "blacklist bcma\n"}), ["blacklist bcma"])
        self.assertEqual(self.missing(recorded=b"blacklist bc\xffma\n", etc={"x.conf": "blacklist bcma\n"}), ["blacklist bcma"])
        root, uki = self.target(etc={"x.conf": "blacklist bcma\n"})
        uki.with_suffix(".modprobe").mkdir()
        self.assertEqual(phases_impl._prebuilt_uki_missing_blacklists(root, uki), ["blacklist bcma"])

    def test_blacklist_for_module_absent_from_initrd_skips_rebuild(self):
        self.assertEqual(
            self.missing(
                recorded="",
                initrd_mods="aesni_intel\nbcma\nssb\n",
                usr={"camera-deps.conf": "blacklist ov08x40\nsoftdep ov08x40 pre: intel_cvs\n"},
            ),
            [],
        )

    def test_blacklist_for_module_present_in_initrd_rebuilds_with_normalization(self):
        self.assertEqual(
            self.missing(
                recorded="",
                initrd_mods="aesni_intel\nbcma\nssb\n",
                usr={"broadcom.conf": "blacklist bcma\nblacklist ov08x40\n"},
                etc={"crypto.conf": "blacklist aesni-intel\n"},
            ),
            ["blacklist aesni-intel", "blacklist bcma"],
        )

    def test_install_directives_always_rebuild_even_with_initrd_mods(self):
        self.assertEqual(
            self.missing(
                recorded="",
                initrd_mods="bcma\n",
                etc={"alias.conf": "install crypto-sha256 /bin/false\n"},
            ),
            ["install crypto-sha256 /bin/false"],
        )

    def test_continued_blacklist_line_rebuilds(self):
        self.assertEqual(
            self.missing(
                recorded="",
                initrd_mods="bcma\n",
                etc={"cont.conf": "blacklist \\\n  bcma\n"},
            ),
            ["blacklist \\"],
        )

    def test_missing_empty_or_corrupt_initrd_mods_falls_back_to_rebuild(self):
        self.assertEqual(
            self.missing(recorded="", initrd_mods=None, usr={"camera.conf": "blacklist ov08x40\n"}),
            ["blacklist ov08x40"],
        )
        self.assertEqual(
            self.missing(recorded="", initrd_mods="", usr={"camera.conf": "blacklist ov08x40\n"}),
            ["blacklist ov08x40"],
        )
        self.assertEqual(
            self.missing(recorded="", initrd_mods=b"bc\xffma\n", usr={"camera.conf": "blacklist ov08x40\n"}),
            ["blacklist ov08x40"],
        )
        root, uki = self.target(recorded="", usr={"camera.conf": "blacklist ov08x40\n"})
        uki.with_suffix(".initrd-mods").mkdir()
        self.assertEqual(phases_impl._prebuilt_uki_missing_blacklists(root, uki), ["blacklist ov08x40"])

    def test_variant_uki_reads_its_own_initrd_mods(self):
        self.assertEqual(
            self.missing(
                recorded="",
                initrd_mods="nvidia_drm\n",
                usr={"camera.conf": "blacklist ov08x40\n"},
                uki_name="prebuilt-uki-n1x.efi",
            ),
            [],
        )


if __name__ == "__main__":
    unittest.main()
