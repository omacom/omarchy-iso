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



    def test_splash_layout_matches_plain_us_and_rejects_non_us_or_variants(self):
        root = self.target(recorded="\n", chosen="us", xkblayout="us")
        layouts = root / "usr/share/omarchy/default/splash/layouts"
        layouts.parent.mkdir(parents=True)
        layouts.write_text(
            "#!/bin/bash\n"
            "unset KEYMAP XKBLAYOUT XKBMODEL XKBVARIANT XKBOPTIONS\n"
            ". \"$1\"\n"
            "if [[ -n ${XKBLAYOUT:-} ]]; then\n"
            "  echo \"XKBLAYOUT=${XKBLAYOUT}\"\n"
            "  if [[ -n ${XKBMODEL:-} ]]; then echo \"XKBMODEL=${XKBMODEL}\"; fi\n"
            "  if [[ -n ${XKBVARIANT:-} ]]; then echo \"XKBVARIANT=${XKBVARIANT}\"; fi\n"
            "  if [[ -n ${XKBOPTIONS:-} ]]; then echo \"XKBOPTIONS=${XKBOPTIONS}\"; fi\n"
            "elif [[ -n ${KEYMAP:-} ]]; then\n"
            "  echo \"KEYMAP=${KEYMAP}\"\n"
            "fi\n"
        )
        layouts.chmod(0o755)
        self.assertTrue(phases_impl._splash_layout_matches(root, b"\n", "us"))

        # Plain US with variant (e.g. colemak) does not match baked plain US.
        (root / "etc/vconsole.conf").write_text("KEYMAP=us\nXKBLAYOUT=us\nXKBVARIANT=colemak\n")
        self.assertFalse(phases_impl._splash_layout_matches(root, b"\n", "us"))

        # Non-US layout (de) does not match baked plain US.
        (root / "etc/vconsole.conf").write_text("KEYMAP=de\nXKBLAYOUT=de\n")
        self.assertFalse(phases_impl._splash_layout_matches(root, b"\n", "us"))

        # systemd-firstboot --keymap=us defaults (pc105+inet + terminate:ctrl_alt_bksp) match baked plain US.
        (root / "etc/vconsole.conf").write_text(
            "KEYMAP=us\nXKBLAYOUT=us\nXKBMODEL=pc105+inet\nXKBOPTIONS=terminate:ctrl_alt_bksp\n"
        )
        self.assertTrue(phases_impl._splash_layout_matches(root, b"\n", "us"))

        # Custom XKBOPTIONS (e.g. caps:escape) must rebuild instead of silently dropping the option.
        (root / "etc/vconsole.conf").write_text("KEYMAP=us\nXKBLAYOUT=us\nXKBOPTIONS=caps:escape\n")
        self.assertFalse(phases_impl._splash_layout_matches(root, b"\n", "us"))

        # Console-only US matches baked plain US.
        (root / "etc/vconsole.conf").write_text("KEYMAP=us\n")
        self.assertTrue(phases_impl._splash_layout_matches(root, b"\n", "us"))

    def test_target_locale_is_utf8_matches_mkinitcpio(self):
        root = self.target(recorded="\n", chosen="us")
        self.assertFalse(phases_impl._target_locale_is_utf8(root))
        (root / "etc/locale.conf").write_text("LANG=en_US.UTF-8\n")
        self.assertTrue(phases_impl._target_locale_is_utf8(root))
        (root / "etc/locale.conf").write_text("LANG=de_DE.utf8\n")
        self.assertTrue(phases_impl._target_locale_is_utf8(root))
        (root / "etc/locale.conf").write_text("LANG=C\n")
        self.assertFalse(phases_impl._target_locale_is_utf8(root))


def _make_splash_test_uki(cmdline_room: int = 1800) -> bytes:
    """Minimal unsigned PE32+ UKI with .cmdline (carrying PLACEHOLDER) and trailing .initrd."""
    import struct
    from orchestrator.uki_cmdline import PLACEHOLDER

    pe_off = 0x80
    opt_size = 240
    file_align = 0x200
    sec_align = 0x1000
    cmdline_body = (f"quiet splash {PLACEHOLDER}" + "x" * (cmdline_room - len(f"quiet splash {PLACEHOLDER}"))).encode()
    initrd_body = b"base-splash-initrd"
    sections_meta = [
        (b".cmdline", cmdline_body),
        (b".initrd\x00", initrd_body),
    ]
    headers_end = pe_off + 24 + opt_size + len(sections_meta) * 40
    cur_raw = (headers_end + file_align - 1) & ~(file_align - 1)
    cur_va = (headers_end + sec_align - 1) & ~(sec_align - 1)
    sec_headers = bytearray()
    sec_bodies = bytearray()
    for name, body in sections_meta:
        vsize = len(body)
        rsize = max(file_align, (vsize + file_align - 1) & ~(file_align - 1))
        sec_headers.extend(name + struct.pack("<IIIIIIHHI", vsize, cur_va, rsize, cur_raw, 0, 0, 0, 0, 0x40000040))
        sec_bodies.extend(body.ljust(rsize, b"\x00"))
        cur_raw += rsize
        cur_va += (max(vsize, rsize) + sec_align - 1) & ~(sec_align - 1)
    dos = bytearray(pe_off)
    dos[0:2] = b"MZ"
    struct.pack_into("<I", dos, 0x3C, pe_off)
    coff = b"PE\x00\x00" + struct.pack("<HHIIIHH", 0x8664, len(sections_meta), 0, 0, 0, opt_size, 0x2022)
    opt = bytearray(opt_size)
    struct.pack_into("<H", opt, 0, 0x20B)
    struct.pack_into("<II", opt, 32, sec_align, file_align)
    struct.pack_into("<I", opt, 56, cur_va)
    struct.pack_into("<I", opt, 60, (headers_end + file_align - 1) & ~(file_align - 1))
    struct.pack_into("<I", opt, 108, 16)
    blob = bytearray(dos + coff + opt + sec_headers)
    blob.extend(b"\x00" * (((headers_end + file_align - 1) & ~(file_align - 1)) - len(blob)))
    blob.extend(sec_bodies)
    return bytes(blob)


class SplashFinalizeLimineBootTest(unittest.TestCase):
    """End-to-end finalize_limine_boot coverage for the omarchy-splash pre-built UKI path."""

    def _make_target(
        self,
        *,
        cmdline: str = "root=UUID=dead-beef rw quiet splash",
        vconsole: str = "KEYMAP=us\nXKBLAYOUT=us\nXKBMODEL=pc105+inet\nXKBOPTIONS=terminate:ctrl_alt_bksp\n",
        locale: str = "LANG=en_US.UTF-8\n",
        baked_keymap: str = "\n",
        baked_utf8: str = "1\n",
        baked_splash: str = "\n",
    ) -> Path:
        target = Path(self.enterContext(tempfile.TemporaryDirectory()))
        for rel, content in {
            "usr/bin/limine-update": "",
            "etc/default/limine": f'ESP_PATH="/boot"\nCUSTOM_UKI_NAME="omarchy"\nKERNEL_CMDLINE[default]+="{cmdline}"\n',
            "etc/snapper/configs/root": "",
            "boot/limine.conf": "/+Omarchy\n",
            "var/lib/omarchy-iso/prebuilt-uki.kernel": "linux-omarchy\n",
            "var/lib/omarchy-iso/prebuilt-uki.keymap": baked_keymap,
            "var/lib/omarchy-iso/prebuilt-uki.keymap-utf8": baked_utf8,
            "var/lib/omarchy-iso/prebuilt-uki.splash": baked_splash,
            "etc/vconsole.conf": vconsole,
            "etc/locale.conf": locale,
        }.items():
            (target / rel).parent.mkdir(parents=True, exist_ok=True)
            (target / rel).write_text(content)
        layouts = target / "usr/share/omarchy/default/splash/layouts"
        layouts.parent.mkdir(parents=True, exist_ok=True)
        layouts.write_text(
            "#!/bin/bash\n"
            "unset KEYMAP XKBLAYOUT XKBMODEL XKBVARIANT XKBOPTIONS\n"
            ". \"$1\"\n"
            "if [[ -n ${XKBLAYOUT:-} ]]; then\n"
            "  echo \"XKBLAYOUT=${XKBLAYOUT}\"\n"
            "  if [[ -n ${XKBMODEL:-} ]]; then echo \"XKBMODEL=${XKBMODEL}\"; fi\n"
            "  if [[ -n ${XKBVARIANT:-} ]]; then echo \"XKBVARIANT=${XKBVARIANT}\"; fi\n"
            "  if [[ -n ${XKBOPTIONS:-} ]]; then echo \"XKBOPTIONS=${XKBOPTIONS}\"; fi\n"
            "elif [[ -n ${KEYMAP:-} ]]; then\n"
            "  echo \"KEYMAP=${KEYMAP}\"\n"
            "fi\n"
        )
        layouts.chmod(0o755)
        (target / "var/lib/omarchy-iso/prebuilt-uki.efi").write_bytes(_make_splash_test_uki())
        return target

    def _run_finalize(self, target: Path, *, size_limit: int | None = None, extra_fw=None):
        calls = []
        real_run = phases_impl.subprocess.run

        def fake_run(cmd, **_kwargs):
            calls.append(list(cmd))
            if "loadkeys" in cmd:
                return types.SimpleNamespace(returncode=0, stdout=b"KMAP_BYTES", stderr=b"")
            if cmd and str(cmd[0]).endswith("/default/splash/layouts"):
                return real_run(cmd, capture_output=True, text=True, check=False)
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        ctx = types.SimpleNamespace(target=target, user_configuration={"kernels": ["linux-omarchy"]})
        firmware = types.SimpleNamespace(has_uefi=lambda: True)
        patches = [
            mock.patch.object(phases_impl.subprocess, "run", fake_run),
            mock.patch.object(phases_impl, "arch", firmware),
            mock.patch.object(phases_impl, "info", lambda *_: None),
            mock.patch.object(phases_impl, "_is_apple_t2_hardware", lambda: False),
        ]
        if size_limit is not None:
            patches.append(mock.patch.object(phases_impl, "_prebuilt_uki_size_limit", lambda: size_limit))
        if extra_fw is not None:
            patches.append(mock.patch.object(phases_impl, "_qualcomm_prebuilt_uki", lambda t, _p: t / "var/lib/omarchy-iso/prebuilt-uki.efi"))
            patches.append(mock.patch.object(phases_impl, "_qualcomm_qcom_firmware_files", lambda _t: extra_fw))
            (target / "var/lib/omarchy-iso/prebuilt-uki-qualcomm.efi").write_bytes(_make_splash_test_uki())
        for cm in patches:
            self.enterContext(cm)
        phases_impl.finalize_limine_boot(ctx)
        return calls

    def test_deploys_prebuilt_splash_uki_for_matching_us_utf8_install(self):
        from orchestrator.uki_cmdline import read_cmdline
        from orchestrator.uki_initrd_append import _parse_trailing_initrd

        target = self._make_target()
        base_bytes = (target / "var/lib/omarchy-iso/prebuilt-uki.efi").read_bytes()
        base_initrd_info = _parse_trailing_initrd(base_bytes[:65536], len(base_bytes))
        assert base_initrd_info is not None
        calls = self._run_finalize(target)
        esp_uki = target / "boot/EFI/Linux/omarchy_linux-omarchy.efi"
        self.assertTrue(esp_uki.is_file())
        self.assertFalse(esp_uki.with_name(f".{esp_uki.name}.staging").exists())
        self.assertTrue(any("--add-uki" in c for c in calls))
        self.assertFalse(any("limine-mkinitcpio" in c for c in calls))
        self.assertEqual(read_cmdline(esp_uki), "root=UUID=dead-beef rw quiet splash")
        deployed_bytes = esp_uki.read_bytes()
        deployed_info = _parse_trailing_initrd(deployed_bytes[:65536], len(deployed_bytes))
        self.assertEqual(deployed_info, base_initrd_info)
        self.assertEqual(
            deployed_bytes[deployed_info["rptr"]:deployed_info["rptr"] + deployed_info["rsize"]],
            base_bytes[base_initrd_info["rptr"]:base_initrd_info["rptr"] + base_initrd_info["rsize"]],
        )

    def test_failed_cmdline_embed_publishes_no_uki_and_cleans_staging(self):
        from orchestrator import uki_cmdline

        target = self._make_target()
        esp_uki = target / "boot/EFI/Linux/omarchy_linux-omarchy.efi"
        staging = esp_uki.with_name(f".{esp_uki.name}.staging")
        calls = []
        real_run = phases_impl.subprocess.run

        def fake_run(cmd, **_kwargs):
            calls.append(list(cmd))
            if cmd and str(cmd[0]).endswith("/default/splash/layouts"):
                return real_run(cmd, capture_output=True, text=True, check=False)
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        def fail_embed(path, _cmdline):
            self.assertEqual(path, staging)
            self.assertFalse(esp_uki.exists())
            return False

        ctx = types.SimpleNamespace(target=target, user_configuration={"kernels": ["linux-omarchy"]})
        firmware = types.SimpleNamespace(has_uefi=lambda: True)
        with mock.patch.object(phases_impl.subprocess, "run", fake_run), \
             mock.patch.object(phases_impl, "arch", firmware), \
             mock.patch.object(phases_impl, "info", lambda *_: None), \
             mock.patch.object(phases_impl, "_is_apple_t2_hardware", lambda: False), \
             mock.patch.object(uki_cmdline, "embed_cmdline", side_effect=fail_embed) as embed_mock:
            with self.assertRaises(RuntimeError):
                phases_impl.finalize_limine_boot(ctx)

        embed_mock.assert_called_once()
        self.assertFalse(esp_uki.exists())
        self.assertFalse(staging.exists())
        self.assertFalse(any("--add-uki" in c for c in calls))

    def test_rebuilds_for_non_us_keyboard_layout(self):
        target = self._make_target(vconsole="KEYMAP=de\nXKBLAYOUT=de\n")
        calls = self._run_finalize(target)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls))
        self.assertFalse(any("--add-uki" in c for c in calls))

    def test_rebuilds_when_target_locale_drops_utf8(self):
        target = self._make_target(locale="LANG=C\n", baked_utf8="1\n")
        calls = self._run_finalize(target)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls))
        self.assertFalse(any("--add-uki" in c for c in calls))

    def test_rebuilds_when_board_firmware_overlay_exceeds_size_limit(self):
        target = self._make_target()
        fw = target / "usr/lib/firmware/qcom/board.bin"
        fw.parent.mkdir(parents=True, exist_ok=True)
        fw.write_bytes(b"FW" * 256)
        base_size = (target / "var/lib/omarchy-iso/prebuilt-uki.efi").stat().st_size
        calls = self._run_finalize(
            target,
            size_limit=base_size,
            extra_fw=[("usr/lib/firmware/qcom/board.bin", fw)],
        )
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls))
        self.assertFalse(any("--add-uki" in c for c in calls))

    def test_rebuilds_when_cmdline_exceeds_reserved_room(self):
        target = self._make_target(cmdline="root=UUID=x " + "a" * 1900)
        calls = self._run_finalize(target)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls))
        self.assertFalse(any("--add-uki" in c for c in calls))


if __name__ == "__main__":
    unittest.main()
