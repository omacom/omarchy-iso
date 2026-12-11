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

import hashlib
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

_TEST_SPLASH_LAYOUTS_SCRIPT = (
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
        layouts.write_text(_TEST_SPLASH_LAYOUTS_SCRIPT)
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

        # Missing vconsole.conf matches baked plain US, but NOT a non-US baked layout.
        (root / "etc/vconsole.conf").unlink()
        self.assertTrue(phases_impl._splash_layout_matches(root, b"\n", "us"))
        self.assertFalse(phases_impl._splash_layout_matches(root, b"XKBLAYOUT=de\n", "de"))


def _make_splash_test_uki(
    cmdline_room: int = 1800,
    *,
    include_linux: bool = True,
    include_initrd: bool = True,
    extra_dtb_sections: int = 0,
) -> bytes:
    """Minimal unsigned PE32+ UKI with .cmdline (carrying PLACEHOLDER), .linux, and trailing .initrd."""
    import struct
    from orchestrator.uki_cmdline import PLACEHOLDER

    pe_off = 0x80
    opt_size = 240
    file_align = 0x200
    sec_align = 0x1000
    cmdline_body = (f"quiet splash {PLACEHOLDER}" + "x" * (cmdline_room - len(f"quiet splash {PLACEHOLDER}"))).encode()
    sections_meta = [(b".cmdline", cmdline_body)]
    if include_linux:
        sections_meta.append((b".linux\x00\x00", b"fake-linux-kernel"))
    for _ in range(extra_dtb_sections):
        sections_meta.append((b".dtbauto", b"dtb"))
    if include_initrd:
        sections_meta.append((b".initrd\x00", b"base-splash-initrd"))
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
        baked_keymap: str = "\n",
        baked_splash: str = "\n",
    ) -> Path:
        target = Path(self.enterContext(tempfile.TemporaryDirectory()))
        for rel, content in {
            "usr/bin/limine-update": "",
            "etc/default/limine": f'ESP_PATH="/boot"\nCUSTOM_UKI_NAME="omarchy"\nKERNEL_CMDLINE[default]+="{cmdline}"\n',
            "etc/snapper/configs/root": "",
            "boot/limine.conf": "/+Omarchy\n",
            "var/lib/omarchy-iso/prebuilt-uki.kernel": "linux-omarchy\n",
            "var/lib/omarchy-iso/prebuilt-uki.kver": "7.3.6-omarchy\n",
            "var/lib/omarchy-iso/prebuilt-uki.keymap": baked_keymap,
            "var/lib/omarchy-iso/prebuilt-uki.splash": baked_splash,
            "usr/lib/modules/7.3.6-omarchy/pkgbase": "linux-omarchy\n",
            "etc/mkinitcpio.conf.d/00-omarchy-hooks.conf": "HOOKS=(base udev omarchy-splash encrypt)\n",
            "etc/vconsole.conf": vconsole,
        }.items():
            (target / rel).parent.mkdir(parents=True, exist_ok=True)
            (target / rel).write_text(content)
        self._record_dropins(target)
        layouts = target / "usr/share/omarchy/default/splash/layouts"
        layouts.parent.mkdir(parents=True, exist_ok=True)
        layouts.write_text(_TEST_SPLASH_LAYOUTS_SCRIPT)
        layouts.chmod(0o755)
        (target / "var/lib/omarchy-iso/prebuilt-uki.efi").write_bytes(_make_splash_test_uki())
        return target

    def _run_finalize(self, target: Path):
        calls = []
        real_run = phases_impl.subprocess.run

        def fake_run(cmd, **kwargs):
            calls.append(list(cmd))
            if cmd and str(cmd[0]).endswith("/default/splash/layouts"):
                return real_run(cmd, **kwargs)
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        ctx = types.SimpleNamespace(target=target, user_configuration={"kernels": ["linux-omarchy"]})
        firmware = types.SimpleNamespace(has_uefi=lambda: True)
        patches = [
            mock.patch.object(phases_impl.subprocess, "run", fake_run),
            mock.patch.object(phases_impl, "arch", firmware),
            mock.patch.object(phases_impl, "info", lambda *_: None),
            mock.patch.object(phases_impl, "_is_apple_t2_hardware", lambda: False),
        ]

        for cm in patches:
            self.enterContext(cm)
        phases_impl.finalize_limine_boot(ctx)
        return calls

    def test_deploys_prebuilt_splash_uki_for_matching_us_install(self):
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
        wl = target / "usr/lib/modprobe.d/broadcom-wl-dkms.conf"
        wl.parent.mkdir(parents=True, exist_ok=True)
        wl.write_text("blacklist bcma\n")
        calls_wl = self._run_finalize(target)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls_wl))
        self.assertFalse(any("--add-uki" in c for c in calls_wl))

    def test_failed_cmdline_embed_publishes_no_uki_and_cleans_staging(self):
        from orchestrator import uki_cmdline

        target = self._make_target()
        esp_uki = target / "boot/EFI/Linux/omarchy_linux-omarchy.efi"
        staging = esp_uki.with_name(f".{esp_uki.name}.staging")
        calls = []
        real_run = phases_impl.subprocess.run

        def fake_run(cmd, **kwargs):
            calls.append(list(cmd))
            if cmd and str(cmd[0]).endswith("/default/splash/layouts"):
                return real_run(cmd, **kwargs)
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

    def test_rebuilds_when_cmdline_exceeds_reserved_room(self):
        target = self._make_target(cmdline="root=UUID=x " + "a" * 1900)
        calls = self._run_finalize(target)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls))
        self.assertFalse(any("--add-uki" in c for c in calls))


    def _record_dropins(self, target: Path) -> None:
        etc = target / "etc"
        lines = []
        main_conf = etc / "mkinitcpio.conf"
        if main_conf.is_file():
            digest = hashlib.sha256(main_conf.read_bytes()).hexdigest()
            lines.append(f"{digest}  mkinitcpio.conf\n")
        conf_dir = etc / "mkinitcpio.conf.d"
        if conf_dir.is_dir():
            for conf in sorted(conf_dir.glob("*.conf")):
                digest = hashlib.sha256(conf.read_bytes()).hexdigest()
                lines.append(f"{digest}  mkinitcpio.conf.d/{conf.name}\n")
        (target / "var/lib/omarchy-iso/prebuilt-uki.dropins").write_text("".join(lines))

    def test_rebuilds_on_added_edited_removed_or_malformed_initramfs_configs(self):
        cases = [
            ("inline_files", lambda etc: (etc / "mkinitcpio.conf.d/50-extra.conf").write_text("[[ -f /etc/extra ]] && FILES+=(/etc/extra)\n")),
            ("conditional_module", lambda etc: (etc / "mkinitcpio.conf.d/50-mod.conf").write_text("if [[ -e /etc/fstab ]]; then MODULES+=(i2c_hid_of); fi\n")),
            ("commented_out_baseline", lambda etc: (etc / "mkinitcpio.conf.d/00-omarchy-hooks.conf").write_text("# cleared\n")),
            ("removed_baseline", lambda etc: (etc / "mkinitcpio.conf.d/00-omarchy-hooks.conf").unlink()),
            ("edited_main_conf", lambda etc: (etc / "mkinitcpio.conf").write_text("FILES=(/etc/new.conf)\n")),
        ]
        for name, mutate in cases:
            with self.subTest(case=name):
                target = self._make_target()
                etc = target / "etc"
                (etc / "mkinitcpio.conf").write_text("FILES=()\n")
                (etc / "mkinitcpio.conf.d").mkdir(parents=True, exist_ok=True)
                (etc / "mkinitcpio.conf.d/00-omarchy-hooks.conf").write_text("HOOKS=(base udev omarchy-splash encrypt)\n")
                self._record_dropins(target)
                mutate(etc)
                calls = self._run_finalize(target)
                self.assertTrue(any("limine-mkinitcpio" in c for c in calls))
                self.assertFalse(any("--add-uki" in c for c in calls))

        # Missing, empty, invalid-UTF8, or malformed prebuilt-uki.dropins must fail closed and rebuild.
        for label, content in (
            ("missing", None),
            ("empty", b""),
            ("invalid_utf8", b"\xff\xfe\n"),
            ("malformed", b"not-a-sha256  00-omarchy-hooks.conf\n"),
        ):
            with self.subTest(dropins=label):
                target = self._make_target()
                p = target / "var/lib/omarchy-iso/prebuilt-uki.dropins"
                if content is None:
                    p.unlink()
                else:
                    p.write_bytes(content)
                calls = self._run_finalize(target)
                self.assertTrue(any("limine-mkinitcpio" in c for c in calls))
                self.assertFalse(any("--add-uki" in c for c in calls))

    def _write_n1x_script(self, target: Path) -> dict[str, str]:
        bodies = {
            "omarchy-n1x-input.conf": "MODULES+=(i2c_mt65xx i2c_hid_acpi)\n",
            "nvidia.conf": "MODULES+=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)\n",
            "omarchy-n1x-nvidia-firmware.conf": (
                "# N1x: the Blackwell GPU boots its GSP from the ga10x firmware. The nvidia\n"
                "# module also lists Turing's (tu10x), which only Turing GPUs load: leave it out\n"
                "# of the initramfs, about 32 MB. mkinitcpio sources this file again after the\n"
                "# hooks run, so add_firmware is wrapped only once. It returns the status of the\n"
                "# firmware it did add, which add_module reads to warn about missing firmware.\n"
                "if declare -F add_firmware >/dev/null && ! declare -F _omarchy_n1x_add_firmware >/dev/null; then\n"
                '  eval "_omarchy_n1x_$(declare -f add_firmware)"\n'
                "  add_firmware() {\n"
                "    local fw\n"
                "    local -a kept=()\n"
                "    local -i status=0\n"
                "    for fw; do\n"
                "      case $fw in\n"
                "        nvidia/*/gsp_tu10x.bin | nvidia/*/ucodes_tu10x.bin) ;;\n"
                '        *) kept+=("$fw") ;;\n'
                "      esac\n"
                "    done\n"
                "    if ((${#kept[@]})); then\n"
                '      _omarchy_n1x_add_firmware "${kept[@]}" || status=$?\n'
                "    fi\n"
                '    return "$status"\n'
                "  }\n"
                "fi\n"
            ),
            "zz-omarchy-n1x-boot-brightness.conf": (
                "_omarchy_n1x_hooks=()\n"
                'for _omarchy_n1x_hook in "${HOOKS[@]}"; do\n'
                '  _omarchy_n1x_hooks+=("$_omarchy_n1x_hook")\n'
                "  [[ $_omarchy_n1x_hook == omarchy-splash || $_omarchy_n1x_hook == plymouth ]] &&\n"
                "    _omarchy_n1x_hooks+=(omarchy-n1x-boot-brightness)\n"
                "done\n"
                'HOOKS=("${_omarchy_n1x_hooks[@]}")\n'
            ),
        }
        script = target / "usr/share/omarchy/install/hardware/n1x.sh"
        script.parent.mkdir(parents=True, exist_ok=True)
        script.write_text("".join(
            f"cat > /etc/mkinitcpio.conf.d/{name} <<'CONF'\n{body}CONF\n"
            for name, body in bodies.items()
        ))
        return bodies

    def test_n1x_splash_allows_exact_n1x_dropins_and_rejects_tampered_or_extra(self):
        target = self._make_target()
        bodies = self._write_n1x_script(target)
        conf_dir = target / "etc/mkinitcpio.conf.d"
        for name, body in bodies.items():
            (conf_dir / name).write_text(body)
        (target / "var/lib/omarchy-iso/prebuilt-uki-n1x.efi").write_bytes(_make_splash_test_uki())
        (target / "var/lib/omarchy-iso/prebuilt-uki-n1x.modules").write_text(
            "MODULES+=(i2c_mt65xx i2c_hid_acpi)\nMODULES+=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)\n"
        )
        (target / "var/lib/omarchy-iso/prebuilt-uki-n1x.modprobe").write_text("blacklist nouveau\n")
        nv = target / "usr/lib/modprobe.d/nvidia-utils.conf"
        nv.parent.mkdir(parents=True, exist_ok=True)
        nv.write_text("blacklist nouveau\n")
        with mock.patch.object(phases_impl, "_installed_arm_platform", lambda _ctx: "n1x"):
            calls = self._run_finalize(target)
        self.assertTrue(any("--add-uki" in c for c in calls))
        self.assertFalse(any("limine-mkinitcpio" in c for c in calls))
        (target / "usr/lib/modprobe.d/extra.conf").write_text("blacklist bcma\n")
        with mock.patch.object(phases_impl, "_installed_arm_platform", lambda _ctx: "n1x"):
            calls_extra = self._run_finalize(target)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls_extra))

        # Any tampering inside an RTX Spark drop-in (unset HOOKS, HOOKS=(), extra hook)
        # or adding an unrelated drop-in must rebuild.
        for label, fname, body in (
            ("tampered_input", "omarchy-n1x-input.conf", "MODULES+=(i2c_mt65xx i2c_hid_acpi)\nHOOKS+=(resume)\n"),
            ("unset_hooks_in_fw", "omarchy-n1x-nvidia-firmware.conf", "unset HOOKS\n"),
            ("empty_hooks_in_brightness", "zz-omarchy-n1x-boot-brightness.conf", "HOOKS=()\n"),
            ("extra_resume", "resume.conf", "HOOKS+=(resume)\n"),
            ("cleared_brightness", "zz-omarchy-n1x-boot-brightness.conf", "# cleared\n"),
        ):
            with self.subTest(n1x_case=label):
                t2 = self._make_target()
                b2 = self._write_n1x_script(t2)
                cd2 = t2 / "etc/mkinitcpio.conf.d"
                for valid_name, valid_body in b2.items():
                    (cd2 / valid_name).write_text(valid_body)
                (cd2 / fname).write_text(body)
                (t2 / "var/lib/omarchy-iso/prebuilt-uki-n1x.efi").write_bytes(_make_splash_test_uki())
                (t2 / "var/lib/omarchy-iso/prebuilt-uki-n1x.modules").write_text(
                    "MODULES+=(i2c_mt65xx i2c_hid_acpi)\nMODULES+=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)\n"
                )
                with mock.patch.object(phases_impl, "_installed_arm_platform", lambda _ctx: "n1x"):
                    c2 = self._run_finalize(t2)
                self.assertTrue(any("limine-mkinitcpio" in c for c in c2))
                self.assertFalse(any("--add-uki" in c for c in c2))

        # Upstream n1x.sh emitting HOOKS=(), HOOKS[3]=resume, _omarchy_n1x_hooks[0]=resume,
        # or MODULES=(...) wipe must fail the builder contract.
        for bad_label, bad_name, bad_body in (
            ("n1x_sh_empty_hooks", "zz-omarchy-n1x-boot-brightness.conf", "HOOKS=()\n"),
            ("n1x_sh_indexed_hook", "zz-omarchy-n1x-boot-brightness.conf", (
                "_omarchy_n1x_hooks=()\n"
                'for _omarchy_n1x_hook in "${HOOKS[@]}"; do\n'
                '  _omarchy_n1x_hooks+=("$_omarchy_n1x_hook")\n'
                "  [[ $_omarchy_n1x_hook == omarchy-splash || $_omarchy_n1x_hook == plymouth ]] &&\n"
                "    _omarchy_n1x_hooks+=(omarchy-n1x-boot-brightness)\n"
                "done\n"
                'HOOKS=("${_omarchy_n1x_hooks[@]}")\n'
                "HOOKS[3]=resume\n"
            )),
            ("n1x_sh_temp_indexed_hook", "zz-omarchy-n1x-boot-brightness.conf", (
                "_omarchy_n1x_hooks=()\n"
                'for _omarchy_n1x_hook in "${HOOKS[@]}"; do\n'
                '  _omarchy_n1x_hooks+=("$_omarchy_n1x_hook")\n'
                "  [[ $_omarchy_n1x_hook == omarchy-splash || $_omarchy_n1x_hook == plymouth ]] &&\n"
                "    _omarchy_n1x_hooks+=(omarchy-n1x-boot-brightness)\n"
                "done\n"
                "_omarchy_n1x_hooks[0]=resume\n"
                'HOOKS=("${_omarchy_n1x_hooks[@]}")\n'
            )),
            ("n1x_sh_modules_wipe", "omarchy-n1x-input.conf", "MODULES=(i2c_mt65xx i2c_hid_acpi)\n"),
            ("n1x_sh_fw_arbitrary_eval", "omarchy-n1x-nvidia-firmware.conf", "eval \"HOOKS+=(resume)\"\n"),
            ("n1x_sh_fw_source", "omarchy-n1x-nvidia-firmware.conf", "source /etc/mkinitcpio.conf.d/extra.conf\n"),
            ("n1x_sh_fw_hooks", "omarchy-n1x-nvidia-firmware.conf", "HOOKS+=(resume)\n"),
            ("n1x_sh_fw_extra_eval_line", "omarchy-n1x-nvidia-firmware.conf", bodies["omarchy-n1x-nvidia-firmware.conf"].replace(
                'eval "_omarchy_n1x_$(declare -f add_firmware)"\n',
                'eval "_omarchy_n1x_$(declare -f add_firmware)"\n  eval "add_file /etc/extra"\n',
            )),
        ):
            with self.subTest(n1x_contract=bad_label):
                t3 = self._make_target()
                b3 = self._write_n1x_script(t3)
                b3[bad_name] = bad_body
                (t3 / "usr/share/omarchy/install/hardware/n1x.sh").write_text("".join(
                    f"cat > /etc/mkinitcpio.conf.d/{n} <<'CONF'\n{bd}CONF\n" for n, bd in b3.items()
                ))
                cd3 = t3 / "etc/mkinitcpio.conf.d"
                for n, bd in b3.items():
                    (cd3 / n).write_text(bd)
                (t3 / "var/lib/omarchy-iso/prebuilt-uki-n1x.efi").write_bytes(_make_splash_test_uki())
                recorded_mods = (
                    "MODULES=(i2c_mt65xx i2c_hid_acpi)\nMODULES+=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)\n"
                    if bad_label == "n1x_sh_modules_wipe"
                    else "MODULES+=(i2c_mt65xx i2c_hid_acpi)\nMODULES+=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)\n"
                )
                (t3 / "var/lib/omarchy-iso/prebuilt-uki-n1x.modules").write_text(recorded_mods)
                with mock.patch.object(phases_impl, "_installed_arm_platform", lambda _ctx: "n1x"):
                    c3 = self._run_finalize(t3)
                self.assertTrue(any("limine-mkinitcpio" in c for c in c3))
                self.assertFalse(any("--add-uki" in c for c in c3))

    def test_enable_uki_no_truncated_missing_sections_and_many_dtb_sections(self):
        from orchestrator.uki_cmdline import read_cmdline

        target = self._make_target()
        dropin = target / "etc/limine-entry-tool.d/zz-omarchy-dgx-spark.conf"
        dropin.parent.mkdir(parents=True, exist_ok=True)
        dropin.write_text("ENABLE_UKI=no\n")
        calls = self._run_finalize(target)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls))
        self.assertFalse(any("--add-uki" in c for c in calls))

        # Truncating the UKI before the end of .initrd must fail preflight and rebuild.
        target2 = self._make_target()
        uki_path = target2 / "var/lib/omarchy-iso/prebuilt-uki.efi"
        uki_path.write_bytes(uki_path.read_bytes()[:-100])
        calls2 = self._run_finalize(target2)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls2))
        self.assertFalse(any("--add-uki" in c for c in calls2))

        # A PE image with .cmdline only (missing .linux/.initrd) must fail splash preflight.
        target3 = self._make_target()
        (target3 / "var/lib/omarchy-iso/prebuilt-uki.efi").write_bytes(
            _make_splash_test_uki(include_linux=False, include_initrd=False)
        )
        calls3 = self._run_finalize(target3)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls3))
        self.assertFalse(any("--add-uki" in c for c in calls3))

        # A Latin-1 byte in a drop-in or prebuilt-uki.modules must not crash finalization.
        target_latin1 = self._make_target()
        (target_latin1 / "etc/mkinitcpio.conf.d/00-omarchy-hooks.conf").write_bytes(
            b"MODULES+=(thunderbolt) # caf\xe9\nHOOKS=(base udev omarchy-splash encrypt)\n"
        )
        (target_latin1 / "var/lib/omarchy-iso/prebuilt-uki.modules").write_bytes(
            b"MODULES+=(thunderbolt) # caf\xe9\n"
        )
        self._record_dropins(target_latin1)
        calls_l1 = self._run_finalize(target_latin1)
        self.assertTrue(any("--add-uki" in c for c in calls_l1))

        # Damaged legacy Plymouth UKIs (truncated, empty, zero-filled, or missing .initrd)
        # must rebuild instead of publishing with a warning.
        for dmg_label, blob in (
            ("truncated", _make_splash_test_uki()[:-100]),
            ("one_byte", b"M"),
            ("empty", b""),
            ("zero_filled", b"\x00" * 4096),
            ("no_initrd", _make_splash_test_uki(include_initrd=False)),
        ):
            with self.subTest(legacy_damaged=dmg_label):
                t_leg = self._make_target()
                (t_leg / "var/lib/omarchy-iso/prebuilt-uki.splash").unlink()
                (t_leg / "var/lib/omarchy-iso/prebuilt-uki.efi").write_bytes(blob)
                c_leg = self._run_finalize(t_leg)
                self.assertTrue(any("limine-mkinitcpio" in c for c in c_leg))
                self.assertFalse(any("--add-uki" in c for c in c_leg))

        # Missing zz-omarchy-n1x-boot-brightness.conf on RTX Spark must rebuild.
        t_n1x_missing = self._make_target()
        b_n1x = self._write_n1x_script(t_n1x_missing)
        (t_n1x_missing / "etc/mkinitcpio.conf.d/omarchy-n1x-input.conf").write_text(b_n1x["omarchy-n1x-input.conf"])
        (t_n1x_missing / "var/lib/omarchy-iso/prebuilt-uki-n1x.efi").write_bytes(_make_splash_test_uki())
        (t_n1x_missing / "var/lib/omarchy-iso/prebuilt-uki-n1x.modules").write_text("MODULES+=(i2c_mt65xx i2c_hid_acpi)\n")
        with mock.patch.object(phases_impl, "_installed_arm_platform", lambda _ctx: "n1x"):
            calls_nm = self._run_finalize(t_n1x_missing)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls_nm))
        self.assertFalse(any("--add-uki" in c for c in calls_nm))

        # A UKI with 120+ .dtbauto sections (section table > 4 KiB) must pass both
        # splash preflight and read_cmdline.
        target4 = self._make_target()
        (target4 / "var/lib/omarchy-iso/prebuilt-uki.efi").write_bytes(
            _make_splash_test_uki(extra_dtb_sections=120)
        )
        calls4 = self._run_finalize(target4)
        self.assertTrue(any("--add-uki" in c for c in calls4))
        self.assertFalse(any("limine-mkinitcpio" in c for c in calls4))
        self.assertEqual(
            read_cmdline(target4 / "boot/EFI/Linux/omarchy_linux-omarchy.efi"),
            "root=UUID=dead-beef rw quiet splash",
        )

        # Generic splash US install where the target kernel lacks thunderbolt:
        # _drop_initramfs_modules_the_kernel_lacks generates zz-omarchy-kernel-modules.conf,
        # and both _initramfs_module_lines and _changed_initramfs_configs must allow reuse.
        t_flt = self._make_target()
        kdir = t_flt / "usr/lib/modules/7.3.6-omarchy"
        kdir.mkdir(parents=True, exist_ok=True)
        (kdir / "pkgbase").write_text("linux-omarchy\n")
        (t_flt / "etc/mkinitcpio.conf.d/thunderbolt_module.conf").write_text("MODULES+=(thunderbolt)\n")
        (t_flt / "var/lib/omarchy-iso/prebuilt-uki.modules").write_text("MODULES+=(thunderbolt)\n")
        self._record_dropins(t_flt)
        flt_calls = []
        real_run_flt = phases_impl.subprocess.run

        def fake_run_flt(cmd, **_kwargs):
            flt_calls.append(list(cmd))
            if cmd and str(cmd[0]).endswith("/default/splash/layouts"):
                return real_run_flt(cmd, capture_output=True, check=False)
            if cmd and cmd[0] == "modinfo":
                return types.SimpleNamespace(returncode=1, stdout="", stderr="Module not found")
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        ctx_flt = types.SimpleNamespace(target=t_flt, user_configuration={"kernels": ["linux-omarchy"]})
        with mock.patch.object(phases_impl.subprocess, "run", fake_run_flt), \
             mock.patch.object(phases_impl, "arch", types.SimpleNamespace(has_uefi=lambda: True)), \
             mock.patch.object(phases_impl, "info", lambda *_: None), \
             mock.patch.object(phases_impl, "_is_apple_t2_hardware", lambda: False):
            phases_impl.finalize_limine_boot(ctx_flt)
        self.assertTrue((t_flt / "etc/mkinitcpio.conf.d" / phases_impl.INITRAMFS_MODULES_CONF).is_file())
        self.assertTrue(any("--add-uki" in c for c in flt_calls))
        self.assertFalse(any("limine-mkinitcpio" in c for c in flt_calls))

        # Non-UTF-8 vconsole.conf, prebuilt-uki.keymap, layouts stderr/stdout, legacy
        # Plymouth vconsole.conf, and prebuilt-uki.kernel must all fail closed and rebuild.
        for bad_kb_label, mutate_kb in (
            ("latin1_vconsole", lambda t: (t / "etc/vconsole.conf").write_bytes(b"KEYMAP=us # caf\xe9\n")),
            ("latin1_baked_keymap", lambda t: (t / "var/lib/omarchy-iso/prebuilt-uki.keymap").write_bytes(b"us\xe9\n")),
            ("latin1_layouts_stderr", lambda t: (t / "usr/share/omarchy/default/splash/layouts").write_bytes(
                b"#!/bin/bash\nprintf 'bad\\xe9\\n' >&2; exit 1\n"
            )),
            ("latin1_layouts_stdout_exit0", lambda t: (t / "usr/share/omarchy/default/splash/layouts").write_bytes(
                b"#!/bin/bash\nprintf 'XKBLAYOUT=us # \\xe9\\n'; exit 0\n"
            )),
            ("legacy_latin1_vconsole", lambda t: (
                (t / "var/lib/omarchy-iso/prebuilt-uki.splash").unlink(),
                (t / "etc/vconsole.conf").write_bytes(b"KEYMAP=us # caf\xe9\n"),
            )),
            ("latin1_prebuilt_kernel", lambda t: (
                (t / "var/lib/omarchy-iso/prebuilt-uki.kernel").write_bytes(b"linux\xe9\n"),
                (t / "var/lib/omarchy-iso/prebuilt-uki-qualcomm.efi").write_bytes(_make_splash_test_uki()),
            )),
        ):
            with self.subTest(bad_kb=bad_kb_label):
                t_kb = self._make_target()
                mutate_kb(t_kb)
                (t_kb / "usr/share/omarchy/default/splash/layouts").chmod(0o755)
                calls_kb = self._run_finalize(t_kb)
                self.assertTrue(any("limine-mkinitcpio" in c for c in calls_kb))
                self.assertFalse(any("--add-uki" in c for c in calls_kb))

        # A failed limine-install must not publish a discoverable UKI to EFI/Linux.
        t_limfail = self._make_target()
        esp_limfail = t_limfail / "boot/EFI/Linux/omarchy_linux-omarchy.efi"
        real_run = phases_impl.subprocess.run

        def fail_limine_install(cmd, **_kwargs):
            if cmd and str(cmd[0]).endswith("/default/splash/layouts"):
                return real_run(cmd, capture_output=True, check=False)
            if "limine-install" in cmd:
                raise RuntimeError("limine-install failed")
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        ctx_lf = types.SimpleNamespace(target=t_limfail, user_configuration={"kernels": ["linux-omarchy"]})
        fw_uefi = types.SimpleNamespace(has_uefi=lambda: True)
        with mock.patch.object(phases_impl.subprocess, "run", fail_limine_install), \
             mock.patch.object(phases_impl, "arch", fw_uefi), \
             mock.patch.object(phases_impl, "info", lambda *_: None), \
             mock.patch.object(phases_impl, "_is_apple_t2_hardware", lambda: False):
            with self.assertRaisesRegex(RuntimeError, "limine-install failed"):
                phases_impl.finalize_limine_boot(ctx_lf)
        self.assertFalse(esp_limfail.exists())
        self.assertFalse(esp_limfail.with_name(f".{esp_limfail.name}.staging").exists())

        # BIOS, ENABLE_UKI=no, unreadable prebuilt-uki.kernel, replaced kernel, and empty
        # kernel inventory must each independently skip candidate probing.
        import shutil
        for mode in (
            "bios",
            "enable_uki_no",
            "unreadable_kernel",
            "unreadable_kver",
            "dir_kver",
            "replaced_kernel",
            "upgraded_kver",
            "empty_kernels",
        ):
            with self.subTest(boot_mode=mode):
                t_bm = self._make_target()
                (t_bm / "var/lib/omarchy-iso/prebuilt-uki-n1x.efi").write_bytes(_make_splash_test_uki())
                (t_bm / "var/lib/omarchy-iso/prebuilt-uki-qualcomm.efi").write_bytes(_make_splash_test_uki())
                (t_bm / "var/lib/omarchy-iso/prebuilt-uki-qualcomm.modules").write_text("pinctrl_glymur\n")
                (t_bm / "var/lib/omarchy-iso/prebuilt-uki-qualcomm.inputs").write_bytes(b"deadbeef  etc/modprobe.d/caf\xe9.conf\n")
                if mode == "enable_uki_no":
                    d = t_bm / "etc/limine-entry-tool.d/zz-no-uki.conf"
                    d.parent.mkdir(parents=True, exist_ok=True)
                    d.write_text("ENABLE_UKI=no\n")
                elif mode == "unreadable_kernel":
                    (t_bm / "var/lib/omarchy-iso/prebuilt-uki.kernel").write_bytes(b"linux\xe9\n")
                elif mode == "unreadable_kver":
                    (t_bm / "var/lib/omarchy-iso/prebuilt-uki.kver").write_bytes(b"7.3.6\xe9\n")
                elif mode == "dir_kver":
                    (t_bm / "var/lib/omarchy-iso/prebuilt-uki.kver").unlink()
                    (t_bm / "var/lib/omarchy-iso/prebuilt-uki.kver").mkdir()
                elif mode == "replaced_kernel":
                    shutil.rmtree(t_bm / "usr/lib/modules/7.3.6-omarchy")
                    k_ptl = t_bm / "usr/lib/modules/7.3.6-ptl"
                    k_ptl.mkdir(parents=True)
                    (k_ptl / "pkgbase").write_text("linux-ptl\n")
                elif mode == "upgraded_kver":
                    shutil.rmtree(t_bm / "usr/lib/modules/7.3.6-omarchy")
                    k_new = t_bm / "usr/lib/modules/7.3.7-omarchy"
                    k_new.mkdir(parents=True)
                    (k_new / "pkgbase").write_text("linux-omarchy\n")
                elif mode == "empty_kernels":
                    shutil.rmtree(t_bm / "usr/lib/modules")
                ctx_bm = types.SimpleNamespace(target=t_bm, user_configuration={"kernels": ["linux-omarchy"]})
                fw_bm = types.SimpleNamespace(has_uefi=lambda m=mode: m != "bios")
                bm_calls = []

                def _must_not_probe(*_a, **_kw):
                    raise AssertionError("boot-mode/kernel gate must skip candidate probing")

                with mock.patch.object(phases_impl.subprocess, "run", lambda cmd, **kw: bm_calls.append(list(cmd)) or types.SimpleNamespace(returncode=0, stdout="", stderr="")), \
                     mock.patch.object(phases_impl, "arch", fw_bm), \
                     mock.patch.object(phases_impl, "info", lambda *_: None), \
                     mock.patch.object(phases_impl, "_is_apple_t2_hardware", lambda: False), \
                     mock.patch.object(phases_impl, "_n1x_prebuilt_uki", _must_not_probe), \
                     mock.patch.object(phases_impl, "_qualcomm_prebuilt_uki", _must_not_probe), \
                     mock.patch.object(phases_impl, "hw_platform", lambda: "aarch64-qualcomm"):
                    phases_impl.finalize_limine_boot(ctx_bm)
                self.assertTrue(any("limine-mkinitcpio" in c for c in bm_calls))
                self.assertFalse(any("--add-uki" in c for c in bm_calls))

        # When hardware setup replaced the image kernel (e.g. linux-omarchy -> linux-ptl),
        # finalization must not publish/register a UKI for the removed kernel.
        t_rep = self._make_target()
        shutil.rmtree(t_rep / "usr/lib/modules/7.3.6-omarchy")
        k_ptl = t_rep / "usr/lib/modules/7.3.6-ptl"
        k_ptl.mkdir(parents=True)
        (k_ptl / "pkgbase").write_text("linux-ptl\n")
        calls_rep = self._run_finalize(t_rep)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls_rep))
        self.assertFalse(any("--add-uki" in c for c in calls_rep))
        self.assertFalse((t_rep / "boot/EFI/Linux/omarchy_linux-omarchy.efi").exists())

        # Unreadable prebuilt-uki.kernel with linux-t2 selected must still write BOOT_ORDER
        # putting linux-t2 first (matching systemd-boot's default-kernel fallback).
        t_t2 = self._make_target()
        (t_t2 / "var/lib/omarchy-iso/prebuilt-uki.kernel").write_bytes(b"linux\xe9\n")
        for kver, pkg in (("7.3.6-omarchy", "linux-omarchy"), ("7.3.6-t2", "linux-t2")):
            kd = t_t2 / "usr/lib/modules" / kver
            kd.mkdir(parents=True, exist_ok=True)
            (kd / "pkgbase").write_text(f"{pkg}\n")
        ctx_t2 = types.SimpleNamespace(target=t_t2, user_configuration={"kernels": ["linux-t2"]})
        t2_calls = []
        with mock.patch.object(phases_impl.subprocess, "run", lambda cmd, **kw: t2_calls.append(list(cmd)) or types.SimpleNamespace(returncode=0, stdout="", stderr="")), \
             mock.patch.object(phases_impl, "arch", types.SimpleNamespace(has_uefi=lambda: True)), \
             mock.patch.object(phases_impl, "info", lambda *_: None), \
             mock.patch.object(phases_impl, "_is_apple_t2_hardware", lambda: True):
            phases_impl.finalize_limine_boot(ctx_t2)
        self.assertIn('BOOT_ORDER="linux-t2, linux-t2-*, *, *fallback, Snapshots"', (t_t2 / "etc/default/limine").read_text())
        self.assertTrue(any("limine-mkinitcpio" in c for c in t2_calls))
        self.assertFalse(any("--add-uki" in c for c in t2_calls))

        # Readable non-default prebuilt-uki.kernel (linux) with unreadable prebuilt-uki.kver
        # must still honor the readable kernel name when writing BOOT_ORDER for linux-omarchy.
        t_kver = self._make_target()
        (t_kver / "var/lib/omarchy-iso/prebuilt-uki.kernel").write_text("linux\n")
        (t_kver / "var/lib/omarchy-iso/prebuilt-uki.kver").write_bytes(b"7.3.6\xe9\n")
        k_stock = t_kver / "usr/lib/modules/7.3.6-arch1"
        k_stock.mkdir(parents=True)
        (k_stock / "pkgbase").write_text("linux\n")
        ctx_kv = types.SimpleNamespace(target=t_kver, user_configuration={"kernels": ["linux-omarchy"]})
        kv_calls = []
        with mock.patch.object(phases_impl.subprocess, "run", lambda cmd, **kw: kv_calls.append(list(cmd)) or types.SimpleNamespace(returncode=0, stdout="", stderr="")), \
             mock.patch.object(phases_impl, "arch", types.SimpleNamespace(has_uefi=lambda: True)), \
             mock.patch.object(phases_impl, "info", lambda *_: None), \
             mock.patch.object(phases_impl, "_is_apple_t2_hardware", lambda: False):
            phases_impl.finalize_limine_boot(ctx_kv)
        self.assertIn('BOOT_ORDER="linux-omarchy, linux-omarchy-*, *, *fallback, Snapshots"', (t_kver / "etc/default/limine").read_text())
        self.assertTrue(any("limine-mkinitcpio" in c for c in kv_calls))
        self.assertFalse(any("--add-uki" in c for c in kv_calls))

        # OSError reading prebuilt-uki.splash or a non-regular marker (directory) must
        # fall back to local build instead of aborting or routing through legacy Plymouth.
        t_sperr = self._make_target()
        real_read_bytes = Path.read_bytes
        with mock.patch.object(
            Path,
            "read_bytes",
            lambda p: (_ for _ in ()).throw(OSError("EIO")) if p.name == "prebuilt-uki.splash" else real_read_bytes(p),
        ):
            calls_sperr = self._run_finalize(t_sperr)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls_sperr))
        self.assertFalse(any("--add-uki" in c for c in calls_sperr))

        t_spdir = self._make_target(vconsole="KEYMAP=us\nXKBLAYOUT=us\nXKBVARIANT=dvorak\n")
        (t_spdir / "var/lib/omarchy-iso/prebuilt-uki.splash").unlink()
        (t_spdir / "var/lib/omarchy-iso/prebuilt-uki.splash").mkdir()
        calls_spdir = self._run_finalize(t_spdir)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls_spdir))
        self.assertFalse(any("--add-uki" in c for c in calls_spdir))

        # Without prebuilt-uki-n1x.efi, finalize_limine_boot must not run _installed_arm_platform.
        t_no_n1x = self._make_target()
        with mock.patch.object(phases_impl, "_installed_arm_platform", side_effect=AssertionError("must not probe RTX Spark without artifact")):
            calls_no_n1x = self._run_finalize(t_no_n1x)
        self.assertTrue(any("--add-uki" in c for c in calls_no_n1x))

        # Corrupted non-UTF-8 byte inside RTX Spark or legacy .modules record must not silently
        # disappear into a false match against a newly added module.
        t_n1x_corrupt = self._make_target()
        b_nc = self._write_n1x_script(t_n1x_corrupt)
        for name, body in b_nc.items():
            (t_n1x_corrupt / "etc/mkinitcpio.conf.d" / name).write_text(body)
        (t_n1x_corrupt / "var/lib/omarchy-iso/prebuilt-uki-n1x.efi").write_bytes(_make_splash_test_uki())
        (t_n1x_corrupt / "var/lib/omarchy-iso/prebuilt-uki-n1x.modules").write_bytes(
            b"MODULES+=(i2c_mt65xx i2c_hid_acpi)\nMODULES+=(nvidia nvidia_modeset nvidia_uvm nvidia_\xe9drm)\n"
        )
        with mock.patch.object(phases_impl, "_installed_arm_platform", lambda _ctx: "n1x"):
            calls_nc = self._run_finalize(t_n1x_corrupt)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls_nc))
        self.assertFalse(any("--add-uki" in c for c in calls_nc))

        t_leg_corrupt = self._make_target()
        (t_leg_corrupt / "var/lib/omarchy-iso/prebuilt-uki.splash").unlink()
        (t_leg_corrupt / "etc/mkinitcpio.conf.d/nvidia.conf").write_text("MODULES+=(nvidia)\n")
        (t_leg_corrupt / "var/lib/omarchy-iso/prebuilt-uki.modules").write_bytes(b"MODULES+=(nv\xe9idia)\n")
        calls_lc = self._run_finalize(t_leg_corrupt)
        self.assertTrue(any("limine-mkinitcpio" in c for c in calls_lc))
        self.assertFalse(any("--add-uki" in c for c in calls_lc))


if __name__ == "__main__":
    unittest.main()
