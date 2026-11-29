#!/usr/bin/python

"""When modprobe.d rules force the UKI to be rebuilt.

The pre-built UKI is built without autodetect, so its initramfs carries drivers
that udev binds by modalias before switch-root. Any non-options modprobe.d file
added or changed after image build (such as broadcom-wl-dkms blacklisting bcma
on BCM4331/BCM4360 MacBooks) never reaches a copied UKI, so the wrong driver
claims the device before wl can. Plain options-only files (fix-fkeys.sh) are
skipped so ordinary installs keep the pre-built UKI fast path.
"""

import errno
import hashlib
import os
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "configs/airootfs/usr/share/omarchy-iso"))

# phases_impl imports the archinstall adapter at module scope, which pulls in
# the archinstall library that only exists on the live ISO.
sys.modules.setdefault(
    "orchestrator.archinstall_adapter",
    types.ModuleType("orchestrator.archinstall_adapter"),
)

from orchestrator import phases_impl  # noqa: E402

BROADCOM_WL = """\
blacklist b43
blacklist b43legacy
blacklist bcm43xx
blacklist bcma
blacklist brcm80211
blacklist brcmfmac
blacklist brcmsmac
blacklist ssb
"""


def _entry(rel: str, text: str | bytes) -> str:
    raw = text.encode("utf-8") if isinstance(text, str) else text
    return f"{hashlib.sha256(raw).hexdigest()}  {rel}\n"


class PrebuiltUkiModprobeTest(unittest.TestCase):
    def target(self, *, recorded=None, uki_name="prebuilt-uki.efi", etc=None, usr=None) -> tuple[Path, Path]:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        state = root / "var/lib/omarchy-iso"
        state.mkdir(parents=True)
        for directory, files in (("etc/modprobe.d", etc), ("usr/lib/modprobe.d", usr)):
            (root / directory).mkdir(parents=True)
            for name, text in (files or {}).items():
                p = root / directory / name
                if isinstance(text, bytes):
                    p.write_bytes(text)
                else:
                    p.write_text(text)
        uki = state / uki_name
        if recorded is not None:
            record = uki.with_suffix(".modprobe")
            if isinstance(recorded, bytes):
                record.write_bytes(recorded)
            else:
                record.write_text(recorded)
        return root, uki

    def changed(self, **kwargs) -> list[str]:
        root, uki = self.target(**kwargs)
        return phases_impl._prebuilt_uki_changed_modprobe(root, uki)

    # --- fast path stays fast -----------------------------------------------

    def test_ordinary_install_uses_prebuilt_uki(self):
        self.assertEqual(
            self.changed(
                recorded="",
                etc={
                    "omarchy-usb-autosuspend.conf": "# comment\noptions usbcore autosuspend=-1\n",
                    "omarchy-toprow.conf": "options hid_apple fnmode=2\n",
                },
                usr={"systemd.conf": "options bonding max_bonds=0\n"},
            ),
            [],
        )

    def test_unchanged_blacklist_and_mask_use_prebuilt_uki(self):
        root, uki = self.target(
            recorded=_entry("etc/modprobe.d/nobeep.conf", "blacklist pcspkr\n")
            + "mask  etc/modprobe.d/vendor.conf\n"
            + _entry("usr/lib/modprobe.d/vendor.conf", "blacklist bcma\n"),
            etc={"nobeep.conf": "blacklist pcspkr\n"},
            usr={"vendor.conf": "blacklist bcma\n"},
        )
        (root / "etc/modprobe.d/vendor.conf").symlink_to("/dev/null")
        self.assertEqual(phases_impl._prebuilt_uki_changed_modprobe(root, uki), [])

    def test_non_conf_dotfiles_and_directories_are_ignored(self):
        root, uki = self.target(
            recorded="",
            etc={".hidden.conf": "blacklist bcma\n"},
            usr={"README": "blacklist nothing\n"},
        )
        (root / "etc/modprobe.d/subdir.conf").mkdir()
        self.assertEqual(phases_impl._prebuilt_uki_changed_modprobe(root, uki), [])

    # --- changes and fail-closed metadata -----------------------------------

    def test_broadcom_wl_blacklist_rebuilds(self):
        self.assertEqual(
            self.changed(recorded="", usr={"broadcom-wl-dkms.conf": BROADCOM_WL}),
            ["usr/lib/modprobe.d/broadcom-wl-dkms.conf"],
        )

    def test_install_whitespace_order_continuations_and_masks_rebuild(self):
        # Whitespace change in install command body.
        self.assertEqual(
            self.changed(
                recorded=_entry("etc/modprobe.d/cmd.conf", 'install bcma test "$B" = "MacBook  Pro"\n'),
                etc={"cmd.conf": 'install bcma test "$B" = "MacBook Pro"\n'},
            ),
            ["etc/modprobe.d/cmd.conf"],
        )
        # Reordered / added earlier install file with identical directive.
        self.assertEqual(
            self.changed(
                recorded=_entry("etc/modprobe.d/50-enable.conf", "install bcma /sbin/modprobe --ignore-install bcma\n")
                + _entry("etc/modprobe.d/90-disable.conf", "install bcma /bin/false\n"),
                etc={
                    "10-disable.conf": "install bcma /bin/false\n",
                    "50-enable.conf": "install bcma /sbin/modprobe --ignore-install bcma\n",
                    "90-disable.conf": "install bcma /bin/false\n",
                },
            ),
            ["etc/modprobe.d/10-disable.conf"],
        )
        # Backslash line continuations or comments ending in \\ are hashed, never misparsed.
        self.assertEqual(
            self.changed(recorded="", etc={"cont.conf": "# note \\\\\nblacklist bcma\n"}),
            ["etc/modprobe.d/cont.conf"],
        )
        # Options-only /etc file shadowing a /usr/lib/modprobe.d vendor blacklist rebuilds.
        self.assertEqual(
            self.changed(
                recorded=_entry("usr/lib/modprobe.d/vendor.conf", "blacklist bcma\n"),
                etc={"vendor.conf": "options dummy numdummies=0\n"},
                usr={"vendor.conf": "blacklist bcma\n"},
            ),
            ["etc/modprobe.d/vendor.conf"],
        )

    def test_missing_record_rebuilds_on_any_blacklist(self):
        self.assertEqual(
            self.changed(recorded=None, etc={"x.conf": "blacklist bcma\n"}),
            ["etc/modprobe.d/x.conf"],
        )

    def test_corrupt_record_nonregular_symlinks_and_eio_fail_closed(self):
        for bad in (b"\xff\xfe\n", "not-a-hash  etc/modprobe.d/x.conf\n", "symlink  etc/modprobe.d/x.conf\n"):
            self.assertEqual(self.changed(recorded=bad), ["(unreadable)"])

        root, uki = self.target()
        uki.with_suffix(".modprobe").mkdir()
        self.assertEqual(phases_impl._prebuilt_uki_changed_modprobe(root, uki), ["(unreadable)"])

        root2, uki2 = self.target()
        uki2.with_suffix(".modprobe").symlink_to("/nonexistent/record")
        self.assertEqual(phases_impl._prebuilt_uki_changed_modprobe(root2, uki2), ["(unreadable)"])

        root_fifo, uki_fifo = self.target()
        os.mkfifo(uki_fifo.with_suffix(".modprobe"))
        self.assertEqual(phases_impl._prebuilt_uki_changed_modprobe(root_fifo, uki_fifo), ["(unreadable)"])

        for target_link in ("/etc/modprobe.d/profiles/broadcom.conf", "profiles/current.conf"):
            root_lnk, uki_lnk = self.target(recorded="")
            (root_lnk / "etc/modprobe.d/lnk.conf").symlink_to(target_link)
            self.assertEqual(phases_impl._prebuilt_uki_changed_modprobe(root_lnk, uki_lnk), ["(unreadable)"])

        root_conf_fifo, uki_conf_fifo = self.target(recorded="")
        os.mkfifo(root_conf_fifo / "etc/modprobe.d/pipe.conf")
        self.assertEqual(phases_impl._prebuilt_uki_changed_modprobe(root_conf_fifo, uki_conf_fifo), ["(unreadable)"])

        root3, uki3 = self.target(recorded="", usr={"x.conf": "blacklist bcma\n"})
        target_conf = root3 / "usr/lib/modprobe.d/x.conf"
        real_lstat = os.lstat

        def fail_lstat(path, *args, **kwargs):
            if os.fspath(path) == str(target_conf):
                raise OSError(errno.EIO, "lstat failed")
            return real_lstat(path, *args, **kwargs)

        with mock.patch.object(os, "lstat", fail_lstat):
            self.assertEqual(phases_impl._prebuilt_uki_changed_modprobe(root3, uki3), ["(unreadable)"])

    def test_platform_uki_uses_its_own_modprobe_record(self):
        self.assertEqual(
            self.changed(
                uki_name="prebuilt-uki-n1x.efi",
                recorded=_entry("usr/lib/modprobe.d/nvidia-utils.conf", "blacklist nouveau\n"),
                usr={"nvidia-utils.conf": "blacklist nouveau\n"},
            ),
            [],
        )


if __name__ == "__main__":
    unittest.main()
