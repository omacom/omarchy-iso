"""The pre-built UKI gets this install's cmdline in place.

It has to boot without a boot loader handing it a cmdline: EFI/Linux/*.efi is
offered as directly bootable by rEFInd, systemd-boot and firmware entries, and
a free-space install booted that way hangs for 90 s on /dev/gpt-auto-root with
no passphrase prompt. The installer writes the real cmdline into the room the
image build reserved. Tested on a synthesised PE image: the embed is in place
(nothing moves, neighbours untouched), it refuses instead of corrupting, the
build reserves the room, and the embed runs before limine-entry-tool pins the
UKI's hash.
"""

import struct
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "configs/airootfs/usr/share/omarchy-iso"))
sys.modules.setdefault(
    "orchestrator.archinstall_adapter",
    types.ModuleType("orchestrator.archinstall_adapter"),
)
from orchestrator import phases_impl  # noqa: E402
from orchestrator.uki_cmdline import PLACEHOLDER, cmdline_fits, embed_cmdline  # noqa: E402

SECTION = 0x400  # where the synthesised image's .cmdline starts
ROOM = 1800
REAL = ("cryptdevice=UUID=8a7c:omarchy_root root=/dev/mapper/omarchy_root rw  quiet splash\n"
        "rd.luks.name=8a7c=omarchy_root")


def uki(cmdline: bytes) -> bytes:
    """A PE image with .cmdline, .linux, and .initrd sections."""
    pe = 0x80
    header = bytearray(SECTION)
    header[:2] = b"MZ"
    struct.pack_into("<I", header, 0x3C, pe)
    header[pe:pe + 4] = b"PE\0\0"
    struct.pack_into("<H", header, pe + 4, 0x8664)   # AMD64 machine
    struct.pack_into("<H", header, pe + 6, 3)        # three sections
    struct.pack_into("<H", header, pe + 20, 0xF0)    # optional header size
    struct.pack_into("<H", header, pe + 24, 0x20B)   # PE32+ optional header magic
    struct.pack_into("<I", header, pe + 24 + 56, 0x4000)   # SizeOfImage
    struct.pack_into("<I", header, pe + 24 + 60, SECTION)  # SizeOfHeaders
    table = pe + 24 + 0xF0
    raw = (len(cmdline) + 0x1FF) & ~0x1FF
    sections = [
        (b".cmdline", len(cmdline), raw, SECTION),
        (b".linux", 16, 0x200, SECTION + raw),
        (b".initrd", 16, 0x200, SECTION + raw + 0x200),
    ]
    for i, (name, vsize, rsize, roff) in enumerate(sections):
        entry = table + 40 * i
        header[entry:entry + 8] = name.ljust(8, b"\0")
        struct.pack_into("<IIII", header, entry + 8, vsize, 0x1000 * (i + 1), rsize, roff)
    return (
        bytes(header)
        + cmdline.ljust(raw, b"\0")
        + b"KERNEL-BYTES-16b".ljust(0x200, b"\0")
        + b"INITRD-BYTES-16b".ljust(0x200, b"\0")
    )


def with_room() -> bytes:
    generic = b"rw quiet splash " + PLACEHOLDER.encode()
    return uki(generic + b"0" * (ROOM - len(generic)))


class EmbedCmdlineTest(unittest.TestCase):
    def setUp(self):
        self.path = Path(self.enterContext(tempfile.TemporaryDirectory())) / "uki.efi"

    def test_the_cmdline_is_written_in_place(self):
        before = with_room()
        self.path.write_bytes(before)
        self.assertTrue(embed_cmdline(self.path, REAL))
        after = self.path.read_bytes()
        self.assertEqual(len(after), len(before), "sections after .cmdline moved")
        section = after[SECTION:SECTION + ROOM]
        self.assertEqual(section.decode().rstrip(" "), " ".join(REAL.split()))
        self.assertNotIn(PLACEHOLDER.encode(), section)
        self.assertEqual(after[:SECTION], before[:SECTION], "PE headers were rewritten")
        self.assertEqual(after[SECTION + ROOM:], before[SECTION + ROOM:], "bytes after .cmdline were touched")

    def test_an_oversized_cmdline_is_refused(self):
        before = with_room()
        self.path.write_bytes(before)
        self.assertFalse(embed_cmdline(self.path, "x" * (ROOM + 1)))
        self.assertEqual(self.path.read_bytes(), before)

    def test_a_uki_without_reserved_room_is_left_alone(self):
        before = uki(b"rw quiet splash")
        self.path.write_bytes(before)
        self.assertFalse(embed_cmdline(self.path, REAL))
        self.assertEqual(self.path.read_bytes(), before)

    def test_something_that_is_not_a_pe_image_is_refused(self):
        self.path.write_bytes(b"not a PE image" * 10)
        self.assertFalse(embed_cmdline(self.path, REAL))

    def test_a_truncated_image_is_refused_untouched(self):
        # Cut inside the COFF header, inside the .cmdline section table entry,
        # and inside the .cmdline section itself (after the placeholder).
        for cut in (0x80 + 10, 0x80 + 24 + 0xF0 + 13, SECTION + 900):
            with self.subTest(cut=hex(cut)):
                before = with_room()[:cut]
                self.path.write_bytes(before)
                self.assertFalse(embed_cmdline(self.path, REAL))
                self.assertEqual(self.path.read_bytes(), before)

    def test_the_image_build_reserves_the_room(self):
        build = (ROOT / "builder/build-root-image.sh").read_text()
        self.assertIn(PLACEHOLDER, build)
        self.assertIn("--cmdline /etc/kernel/cmdline.prebuilt-uki", build)


class EmbedBeforeTheHashTest(unittest.TestCase):
    """limine-entry-tool --add-uki records the UKI's BLAKE2B hash in the boot
    entry, so the cmdline has to be in the file by then."""

    CMDLINE = "root=UUID=dead-beef rw quiet"

    def test_the_uki_carries_the_cmdline_when_limine_hashes_it(self):
        target = Path(self.enterContext(tempfile.TemporaryDirectory()))
        for path, text in {
            "usr/bin/limine-update": "",
            "etc/default/limine": f'ESP_PATH="/boot"\nCUSTOM_UKI_NAME="omarchy"\nKERNEL_CMDLINE[default]+="{self.CMDLINE}"\n',
            "etc/snapper/configs/root": "",
            "boot/limine.conf": "/+Omarchy\n",
            "var/lib/omarchy-iso/prebuilt-uki.kernel": "linux-omarchy\n",
            "usr/lib/modules/7.3.6-omarchy/pkgbase": "linux-omarchy\n",
        }.items():
            (target / path).parent.mkdir(parents=True, exist_ok=True)
            (target / path).write_text(text)
        (target / "var/lib/omarchy-iso/prebuilt-uki.efi").write_bytes(with_room())
        esp_uki = target / "boot/EFI/Linux/omarchy_linux-omarchy.efi"

        hashed = []

        def run(cmd, **_kwargs):
            if "--add-uki" in cmd:
                hashed.append(esp_uki.read_bytes())
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        ctx = types.SimpleNamespace(target=target, user_configuration={"kernels": ["linux-omarchy"]})
        firmware = types.SimpleNamespace(has_uefi=lambda: True)
        with mock.patch.object(phases_impl.subprocess, "run", run), \
             mock.patch.object(phases_impl, "arch", firmware), \
             mock.patch.object(phases_impl, "info", lambda *_: None), \
             mock.patch.object(phases_impl, "_is_apple_t2_hardware", lambda: False):
            phases_impl.finalize_limine_boot(ctx)

        self.assertEqual(len(hashed), 1, "limine-entry-tool --add-uki did not run once")
        self.assertIn(self.CMDLINE.encode(), hashed[0][SECTION:SECTION + ROOM])


class PrebuiltUkiNameTest(unittest.TestCase):
    """The pre-built UKI goes where validate_boot looks for it:
    <CUSTOM_UKI_NAME>_<kernel>.efi, as limine-mkinitcpio would name it."""

    def test_the_uki_takes_the_configured_name(self):
        target = Path(self.enterContext(tempfile.TemporaryDirectory()))
        for path, text in {
            "usr/bin/limine-update": "",
            "etc/default/limine": 'ESP_PATH="/boot"\nCUSTOM_UKI_NAME="custom"\nKERNEL_CMDLINE[default]+="root=UUID=x rw"\n',
            "etc/snapper/configs/root": "",
            "boot/limine.conf": "/+Omarchy\n",
            "var/lib/omarchy-iso/prebuilt-uki.kernel": "linux-omarchy\n",
            "usr/lib/modules/7.3.6-omarchy/pkgbase": "linux-omarchy\n",
        }.items():
            (target / path).parent.mkdir(parents=True, exist_ok=True)
            (target / path).write_text(text)
        (target / "var/lib/omarchy-iso/prebuilt-uki.efi").write_bytes(with_room())

        registered = []

        def run(cmd, **_kwargs):
            if "--add-uki" in cmd:
                registered.append(cmd[cmd.index("--add-uki") + 2])
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        ctx = types.SimpleNamespace(target=target, user_configuration={"kernels": ["linux-omarchy"]})
        firmware = types.SimpleNamespace(has_uefi=lambda: True)
        with mock.patch.object(phases_impl.subprocess, "run", run), \
             mock.patch.object(phases_impl, "arch", firmware), \
             mock.patch.object(phases_impl, "info", lambda *_: None), \
             mock.patch.object(phases_impl, "_is_apple_t2_hardware", lambda: False):
            phases_impl.finalize_limine_boot(ctx)

        self.assertTrue((target / "boot/EFI/Linux/custom_linux-omarchy.efi").is_file())
        self.assertFalse((target / "boot/EFI/Linux/omarchy_linux-omarchy.efi").exists())
        self.assertEqual(registered, ["/boot/EFI/Linux/custom_linux-omarchy.efi"])

    def test_without_a_valid_name_the_machine_id_names_it(self):
        target = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (target / "etc").mkdir()
        (target / "etc/machine-id").write_text("0123456789abcdef0123456789abcdef\n")
        for config, prefix in [
            ('CUSTOM_UKI_NAME="omarchy"\n', "omarchy"),
            ("", "0123456789abcdef0123456789abcdef"),
            ('CUSTOM_UKI_NAME=""\n', "0123456789abcdef0123456789abcdef"),
            # limine-mkinitcpio warns and falls back for anything but a-z0-9.
            ('CUSTOM_UKI_NAME="My-Omarchy"\n', "0123456789abcdef0123456789abcdef"),
            # Bash drops a trailing comment, quoted value or not.
            ("CUSTOM_UKI_NAME=omarchy # custom name\n", "omarchy"),
            ('CUSTOM_UKI_NAME="omarchy" # custom name\n', "omarchy"),
        ]:
            with self.subTest(config=config):
                self.assertEqual(phases_impl._uki_prefix(target, config), prefix)


    def test_cmdline_fits_checks_room_without_modifying_uki(self):
        from orchestrator.uki_cmdline import uki_sections_intact

        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "test.efi"
            orig = with_room()
            path.write_bytes(orig)
            self.assertTrue(cmdline_fits(path, REAL))
            self.assertTrue(uki_sections_intact(path))
            self.assertFalse(cmdline_fits(path, "x" * (ROOM + 1)))
            self.assertEqual(path.read_bytes(), orig)

            # Zeroed magic, PE32 (0x10B) on 64-bit EFI, and non-64-bit machine must all fail.
            for label, off, val in (
                ("zero_magic", 24, 0),
                ("pe32_magic", 24, 0x10B),
                ("i386_machine", 4, 0x14C),
            ):
                with self.subTest(bad_pe=label):
                    bad = bytearray(orig)
                    struct.pack_into("<H", bad, 0x80 + off, val)
                    path.write_bytes(bytes(bad))
                    self.assertFalse(uki_sections_intact(path))
                    self.assertFalse(cmdline_fits(path, REAL, require_boot_sections=True))
                    self.assertFalse(embed_cmdline(path, REAL))

            # Truncated optional header (64B) with valid moved section table must still fail.
            short_opt = bytearray(orig)
            old_table = 0x80 + 24 + 0xF0
            new_table = 0x80 + 24 + 64
            struct.pack_into("<H", short_opt, 0x80 + 20, 64)
            short_opt[new_table:new_table + 120] = orig[old_table:old_table + 120]
            path.write_bytes(bytes(short_opt))
            self.assertFalse(uki_sections_intact(path))
            self.assertFalse(cmdline_fits(path, REAL, require_boot_sections=True))
            self.assertFalse(embed_cmdline(path, REAL))

            # Overlapping raw/virtual ranges, RVA past SizeOfImage, and raw data inside
            # SizeOfHeaders padding must all fail both preflight checks and embed_cmdline.
            table = 0x80 + 24 + 0xF0
            initrd_roff = struct.unpack_from("<I", orig, table + 40 * 2 + 20)[0]
            initrd_rva = struct.unpack_from("<I", orig, table + 40 * 2 + 12)[0]
            for label, sec_idx, field_off, bad_val in (
                ("raw_overlap", 1, 20, initrd_roff),
                ("virt_overlap", 1, 12, initrd_rva),
                ("rva_past_size_of_image", 1, 12, 0x5000),
                ("raw_inside_size_of_headers", 0, 20, SECTION - 0x100),
            ):
                with self.subTest(bad_bounds=label):
                    mutated = bytearray(orig)
                    struct.pack_into("<I", mutated, table + 40 * sec_idx + field_off, bad_val)
                    path.write_bytes(bytes(mutated))
                    self.assertFalse(uki_sections_intact(path))
                    self.assertFalse(cmdline_fits(path, REAL, require_boot_sections=True))
                    self.assertFalse(embed_cmdline(path, REAL))

            # Data directory table extending past SizeOfOptionalHeader (240B header + 17 dirs) must fail
            # while leaving the section table intact so only the directory-bounds check rejects it.
            bad_dirs = bytearray(orig)
            struct.pack_into("<I", bad_dirs, 0x80 + 24 + 108, 17)
            path.write_bytes(bytes(bad_dirs))
            self.assertFalse(uki_sections_intact(path))
            self.assertFalse(cmdline_fits(path, REAL, require_boot_sections=True))

            # Raw-backed section with VirtualSize=0 reusing .linux's RVA must fail virtual overlap check.
            bad_vzero = bytearray(orig)
            linux_rva = struct.unpack_from("<I", bad_vzero, table + 40 * 1 + 12)[0]
            struct.pack_into("<I", bad_vzero, table + 40 * 2 + 8, 0)         # .initrd VirtualSize=0 (raw_size=0x200)
            struct.pack_into("<I", bad_vzero, table + 40 * 2 + 12, linux_rva)  # overlaps .linux RVA
            path.write_bytes(bytes(bad_vzero))
            self.assertFalse(uki_sections_intact(path))
            self.assertFalse(cmdline_fits(path, REAL))

            # read_cmdline must return None on OSError and on UKIs truncated past .cmdline.
            from orchestrator.uki_cmdline import extract_initrd, read_cmdline
            self.assertIsNone(read_cmdline(Path(tmp) / "missing.efi"))
            path.write_bytes(orig[:-0x100])  # trims .initrd after intact .cmdline
            self.assertIsNone(read_cmdline(path))

            # extract_initrd writes exact .initrd bytes, appends 4-byte-aligned
            # extra CPIO when given, and refuses truncated/corrupt images without
            # leaving a partial output file behind.
            dest = Path(tmp) / "initrd.img"
            self.assertFalse(extract_initrd(path, dest))
            self.assertFalse(dest.exists())
            path.write_bytes(orig)
            self.assertTrue(extract_initrd(path, dest))
            self.assertEqual(dest.read_bytes(), b"INITRD-BYTES-16b")

            # Verify 4-byte padding when .initrd virtual_size is not a multiple of 4.
            odd = bytearray(orig)
            struct.pack_into("<I", odd, table + 40 * 2 + 8, 13)
            path.write_bytes(bytes(odd))
            self.assertTrue(extract_initrd(path, dest, extra_cpio=b"EXTRA"))
            self.assertEqual(dest.read_bytes(), b"INITRD-BYTES-" + b"\x00\x00\x00" + b"EXTRA")


if __name__ == "__main__":
    unittest.main()
