"""An OEM's bundle is checked when the ISO is built: what first-boot setup
would draw wrong stops the build."""

import gzip
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FIXTURE = ROOT / "test/unit/fixtures/oem"
SHARE = ROOT / "configs/airootfs/usr/share/omarchy-iso"
TERMINUS = Path("/usr/share/kbd/consolefonts")


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


bundle = load("oem_bundle", ROOT / "builder/oem-bundle.py")


class OemBundleTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        self.output = self.dir / "staged"

    def config(self, **overrides):
        """A config beside an agreement that passes, with the given keys changed."""
        (self.dir / "eula.txt").write_text("You may use this computer.\n")
        config = {"name": "Acme", "eula": {"file": "eula.txt"}} | overrides
        path = self.dir / "oem.json"
        path.write_text(json.dumps({key: value for key, value in config.items() if value is not None}))
        return path

    def refused(self, pattern, config):
        with self.assertRaisesRegex(bundle.BundleError, pattern):
            bundle.stage(self.output, config)
        self.assertFalse(self.output.exists() and any(self.output.iterdir()), "a refused bundle left files behind")

    def test_the_example_bundle_is_laid_out_as_the_installer_reads_it(self):
        bundle.stage(self.output, FIXTURE / "oem.json")

        self.assertEqual(json.loads((self.output / "oem.json").read_text()), {
            "name": "Acme Computers",
            "eula_title": "Acme Computers License Agreement",
        })
        self.assertEqual((self.output / "eula.txt").read_text(), (FIXTURE / "eula.txt").read_text())

    def test_text_beyond_ascii_is_laid_out_as_itself(self):
        bundle.stage(self.output, self.config(name="Ωmega Größe — Ελλάδα"))
        laid_out = (self.output / "oem.json").read_text(encoding="utf-8")
        self.assertIn("Ωmega Größe — Ελλάδα", laid_out)
        self.assertNotIn("\\u", laid_out)

    def test_text_is_normalised_for_the_console(self):
        config = self.config()
        (self.dir / "eula.txt").write_text("One\r\n\tindented “quoted” – ok ©\r\n\r\n")
        bundle.stage(self.output, config)
        self.assertEqual((self.output / "eula.txt").read_text(), "One\n    indented “quoted” – ok ©\n")

    def test_a_config_setup_cannot_use_is_refused(self):
        cases = {
            "unknown key \"elua\"": {"elua": {"file": "eula.txt"}},
            "\"name\" is required": {"name": None},
            "\"name\" must be a line of text": {"name": "  "},
            "\"name\" is 61 characters": {"name": "A" * 61},
            "\"name\" has .*U\\+001B": {"name": "Acme\x1b[31m"},
            "\"name\" has '東'": {"name": "東京"},
            "\"name\" has 'ǅ'": {"name": "ǅ is Latin the font lacks"},
            "unknown key \"logo\"": {"logo": "logo.txt"},
            "unknown key \"color\"": {"color": "#ff9e64"},
            "unknown key \"tagline\"": {"tagline": "Built by Acme"},
            "\"eula\" is required": {"eula": None},
            "unknown key \"text\" in \"eula\"": {"eula": {"file": "eula.txt", "text": "x"}},
            "\"eula\" needs a \"file\"": {"eula": {"title": "Agreement"}},
            "the agreement not found": {"eula": {"file": "missing.txt"}},
        }
        for pattern, overrides in cases.items():
            with self.subTest(pattern=pattern):
                self.refused(pattern, self.config(**overrides))

    def test_an_agreement_the_console_cannot_show_is_refused(self):
        cases = {
            "line 2 has '使'": "Terms\n使用許諾契約\n".encode(),
            "line 1 has .*U\\+001B": b"\x1b]P0ffffff accept\n",
            "line 1 has .*RIGHT-TO-LEFT OVERRIDE": "‮terms\n".encode(),
            "must be UTF-8": b"\xff\xfe terms",
            "the agreement is empty": b"\n\n",
        }
        for pattern, eula in cases.items():
            with self.subTest(pattern=pattern):
                config = self.config()
                (self.dir / "eula.txt").write_bytes(eula)
                self.refused(pattern, config)

    def test_the_characters_accepted_are_the_console_fonts(self):
        font = load("console_font", SHARE / "console-font.py")
        for size in ("ter-v16b", "ter-v32b"):
            source = TERMINUS / f"{size}.psf.gz"
            if not source.exists():
                self.skipTest("terminus-font is not installed")
            width, height, glyphs, table = font.read_font(gzip.decompress(source.read_bytes()))
            font.patch(width, height, glyphs, table)
            # Not the glyphs for NUL and for a character the font lacks.
            drawn = {chr(codepoint) for codepoints in table for codepoint in codepoints} - {"\x00", "\ufffd"}
            self.assertEqual(bundle.CONSOLE_TEXT, drawn, size)


if __name__ == "__main__":
    unittest.main()
