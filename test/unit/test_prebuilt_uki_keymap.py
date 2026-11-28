#!/usr/bin/python

"""When a chosen keyboard layout forces the UKI to be rebuilt.

The pre-built UKI is baked at image build time, where mkinitcpio's `keymap`
hook compiles the layout named by /etc/vconsole.conf into the initramfs. The
installer writes the user's choice to the target afterwards, so a UKI that is
only copied keeps the image's layout — and the LUKS passphrase prompt runs from
that initramfs. A passphrase enrolled under AZERTY is then untypeable at a
QWERTY prompt and the owner is locked out of a fresh install (omarchy#8196).

Two failure directions, and the test pins both, because they trade off against
each other and the tempting default is wrong in one of them:

  * missing the mismatch ships the lockout;
  * reporting a mismatch that is not there costs every ordinary install a ~4 s
    UKI rebuild it does not need.

The empty-file case is the live one: images carry no /etc/vconsole.conf, so
build-root-image.sh records an empty keymap, which means "mkinitcpio fell back
to us" and not "a keymap of ''". Reading it literally would make every us
install rebuild.
"""

import sys
import tempfile
import types
import unittest
from unittest import mock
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


class PrebuiltUkiKeymapTest(unittest.TestCase):
    def target(self, *, recorded=None, chosen=None, xkblayout="gb", xkbvariant="") -> Path:
        """A stand-in install target. recorded=None omits the file entirely
        (an image built before it existed); chosen=None omits vconsole.conf."""
        root = Path(tempfile.mkdtemp())
        (root / "var/lib/omarchy-iso").mkdir(parents=True)
        (root / "etc").mkdir()
        if recorded is not None:
            (root / "var/lib/omarchy-iso/prebuilt-uki.keymap").write_text(recorded)
        if chosen is not None:
            variant = f"XKBVARIANT={xkbvariant}\n" if xkbvariant else ""
            (root / "etc/vconsole.conf").write_text(
                f"KEYMAP={chosen}\nXKBLAYOUT={xkblayout}\n{variant}FONT=default8x16\n"
            )
        return root

    def stale(self, **kwargs) -> str:
        return phases_impl._prebuilt_uki_keymap_stale(self.target(**kwargs))

    # --- the fast path must stay fast ---------------------------------------

    def test_empty_record_means_us_not_a_keymap_of_empty_string(self):
        """The live case: no /etc/vconsole.conf in the image, so the recorded
        keymap is empty. A plain us install must NOT be pushed off the
        pre-built UKI by it."""
        self.assertEqual(self.stale(recorded="\n", chosen="us"), "")

    def test_matching_keymap_uses_the_prebuilt_uki(self):
        self.assertEqual(self.stale(recorded="uk\n", chosen="uk"), "")

    def test_no_keyboard_choice_uses_the_prebuilt_uki(self):
        self.assertEqual(self.stale(recorded="", chosen=None), "")

    def test_nonlatin_layout_matches_a_us_prebuilt_uki(self):
        """omarchy_hooks.conf keeps vconsole.conf out of the initramfs for
        non-Latin layouts, so a us-baked UKI already matches."""
        for keymap, xkb in (("ua", "ua,us"), ("bg-cp1251", "bg,us"), ("kyrgyz", "kg,us"), ("ru", "ru,us")):
            with self.subTest(keymap=keymap):
                self.assertEqual(self.stale(recorded="\n", chosen=keymap, xkblayout=xkb), "")
                self.assertEqual(self.stale(recorded="de-latin1\n", chosen=keymap, xkblayout=xkb), keymap)

    def test_serbian_latin_is_still_embedded_against_a_us_prebuilt_uki(self):
        self.assertEqual(self.stale(recorded="\n", chosen="sr-latin", xkblayout="rs", xkbvariant="latin"), "sr-latin")

    # --- the lockout must be caught -----------------------------------------

    def test_non_us_layout_against_an_empty_record_rebuilds(self):
        """omarchy#8196 exactly: image baked us, user picked uk."""
        self.assertEqual(self.stale(recorded="\n", chosen="uk"), "uk")

    def test_non_us_layout_against_an_absent_record_rebuilds(self):
        """An image predating the recording is assumed to have baked us, so a
        different choice still rebuilds rather than silently shipping the
        lockout."""
        self.assertEqual(self.stale(recorded=None, chosen="fr"), "fr")

    def test_differing_recorded_keymap_rebuilds(self):
        self.assertEqual(self.stale(recorded="us\n", chosen="de-latin1"), "de-latin1")

    # --- parsing ------------------------------------------------------------

    def test_quoted_and_padded_keymap_is_read(self):
        root = self.target(recorded="uk\n")
        (root / "etc/vconsole.conf").write_text('  KEYMAP="uk"  \nFONT=default8x16\n')
        self.assertEqual(phases_impl._prebuilt_uki_keymap_stale(root), "")

    def test_commented_keymap_is_not_a_choice(self):
        root = self.target(recorded="\n")
        (root / "etc/vconsole.conf").write_text("#KEYMAP=fr\nFONT=default8x16\n")
        self.assertEqual(phases_impl._prebuilt_uki_keymap_stale(root), "")



    def test_splash_vconsole_bytes_uses_layouts_helper_for_xkb_and_rejects_console_only(self):
        root = self.target(recorded="\n", chosen="de-latin1", xkblayout="de")
        layouts = root / "usr/share/omarchy/default/splash/layouts"
        layouts.parent.mkdir(parents=True)
        layouts.write_text(
            "#!/bin/bash\n"
            "unset KEYMAP XKBLAYOUT\n"
            ". \"$1\"\n"
            "if [[ -n ${XKBLAYOUT:-} ]]; then\n"
            "  echo \"XKBLAYOUT=${XKBLAYOUT},us\"\n"
            "else\n"
            "  echo \"KEYMAP=${KEYMAP:-}\"\n"
            "fi\n"
        )
        layouts.chmod(0o755)
        self.assertEqual(phases_impl._splash_vconsole_bytes(root), b"XKBLAYOUT=de,us\n")

        # Console-only keymap with no XKBLAYOUT returns None so finalize_limine_boot
        # falls back to building the UKI on the machine with keymap hook.
        (root / "etc/vconsole.conf").write_text("KEYMAP=dvorak\n")
        self.assertIsNone(phases_impl._splash_vconsole_bytes(root))



    def test_compile_console_keymap_matches_mkinitcpio_utf8_flag(self):
        root = self.target(recorded="\n", chosen="de-latin1")
        with mock.patch.object(
            phases_impl.subprocess,
            "run",
            return_value=types.SimpleNamespace(returncode=0, stdout=b"MAPDATA"),
        ) as run_mock:
            self.assertEqual(phases_impl._compile_console_keymap(root, "de-latin1", utf8=True), b"MAPDATA")
            self.assertEqual(run_mock.call_args.args[0], ["arch-chroot", str(root), "loadkeys", "-q", "-u", "de-latin1", "-b"])
            self.assertEqual(phases_impl._compile_console_keymap(root, "de-latin1", utf8=False), b"MAPDATA")
            self.assertEqual(run_mock.call_args.args[0], ["arch-chroot", str(root), "loadkeys", "-q", "de-latin1", "-b"])
        with mock.patch.object(phases_impl.subprocess, "run", side_effect=OSError("missing")):
            self.assertIsNone(phases_impl._compile_console_keymap(root, "de-latin1"))
        self.assertIsNone(phases_impl._compile_console_keymap(root, ""))
        self.assertIsNone(phases_impl._compile_console_keymap(root, "@kernel"))

    def test_target_locale_is_utf8_matches_mkinitcpio(self):
        root = self.target(recorded="\n", chosen="de-latin1")
        self.assertFalse(phases_impl._target_locale_is_utf8(root))
        (root / "etc/locale.conf").write_text("LANG=en_US.UTF-8\n")
        self.assertTrue(phases_impl._target_locale_is_utf8(root))
        (root / "etc/locale.conf").write_text("LANG=de_DE.utf8\n")
        self.assertTrue(phases_impl._target_locale_is_utf8(root))
        (root / "etc/locale.conf").write_text("LANG=C\n")
        self.assertFalse(phases_impl._target_locale_is_utf8(root))


if __name__ == "__main__":
    unittest.main()
