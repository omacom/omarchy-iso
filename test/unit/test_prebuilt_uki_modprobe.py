#!/usr/bin/python

"""When a driver blacklist forces the UKI to be rebuilt.

The pre-built UKI is built without autodetect, so its initramfs carries drivers
that udev binds by modalias before switch-root. A blacklist added later by a
hardware script (broadcom-wl-dkms blacklisting bcma on BCM4331/BCM4360 MacBooks)
never reaches a copied UKI, so bcma claims the card before wl can. options lines
are ignored because fix-fkeys.sh writes one on nearly every install.
"""

import sys
import tempfile
import types
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "configs/airootfs/usr/share/omarchy-iso"))

# phases_impl imports the archinstall adapter at module scope, which pulls in
# the archinstall library that only exists on the live ISO.
sys.modules.setdefault(
    "orchestrator.archinstall_adapter",
    types.ModuleType("orchestrator.archinstall_adapter"),
)

from orchestrator import phases_impl  # noqa: E402


class PrebuiltUkiModprobeTest(unittest.TestCase):
    def target(self, *, recorded=None, etc=None, usr=None) -> tuple[Path, Path]:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        state = root / "var/lib/omarchy-iso"
        state.mkdir(parents=True)
        for directory, files in (("etc/modprobe.d", etc), ("usr/lib/modprobe.d", usr)):
            (root / directory).mkdir(parents=True)
            for name, text in (files or {}).items():
                (root / directory / name).write_text(text)
        uki = state / "prebuilt-uki.efi"
        if recorded is not None:
            record = uki.with_suffix(".modprobe")
            if isinstance(recorded, bytes):
                record.write_bytes(recorded)
            else:
                record.write_text(recorded)
        return root, uki

    def missing(self, **kwargs) -> list[str]:
        root, uki = self.target(**kwargs)
        return phases_impl._prebuilt_uki_missing_blacklists(root, uki)

    def test_ordinary_install_uses_prebuilt_uki(self):
        self.assertEqual(
            self.missing(
                recorded="",
                etc={
                    "omarchy-usb-autosuspend.conf": "options usbcore autosuspend=-1\n",
                    "omarchy-toprow.conf": "options hid_apple fnmode=2\n",
                },
                usr={"systemd.conf": "options bonding max_bonds=0\n"},
            ),
            [],
        )

    def test_blacklist_already_in_image_uses_prebuilt_uki(self):
        self.assertEqual(
            self.missing(recorded="blacklist pcspkr\n", etc={"nobeep.conf": "blacklist  pcspkr\n"}),
            [],
        )

    def test_non_conf_dotfiles_and_broken_symlinks_are_ignored(self):
        root, uki = self.target(
            recorded="",
            etc={".hidden.conf": "blacklist bcma\n"},
            usr={"README": "blacklist nothing\n"},
        )
        (root / "etc/modprobe.d/masked.conf").symlink_to("/dev/null")
        (root / "etc/modprobe.d/dangling.conf").symlink_to("/nonexistent/mask")
        (root / "etc/modprobe.d/subdir.conf").mkdir()
        self.assertEqual(phases_impl._prebuilt_uki_missing_blacklists(root, uki), [])

    def test_install_override_rebuilds(self):
        self.assertEqual(
            self.missing(recorded="", etc={"nouveau.conf": "install nouveau /bin/false\n"}),
            ["install nouveau /bin/false"],
        )

    def test_missing_or_corrupt_record_rebuilds_on_blacklist(self):
        self.assertEqual(self.missing(recorded=None, etc={"x.conf": "blacklist bcma\n"}), ["blacklist bcma"])
        self.assertEqual(self.missing(recorded=b"blacklist bc\xffma\n", etc={"x.conf": "blacklist bcma\n"}), ["blacklist bcma"])
        root, uki = self.target(etc={"x.conf": "blacklist bcma\n"})
        uki.with_suffix(".modprobe").mkdir()
        self.assertEqual(phases_impl._prebuilt_uki_missing_blacklists(root, uki), ["blacklist bcma"])


if __name__ == "__main__":
    unittest.main()
