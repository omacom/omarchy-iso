"""The installer's translations: catalogs in step with English and the code that
reads them, drawable by the live console font, and the chosen language handed
to the installed system."""

import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import types
import unicodedata
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SHARE = ROOT / "configs/airootfs/usr/share/omarchy-iso"
I18N = SHARE / "i18n"
SOURCES = (
    ROOT / "configs/airootfs/root/configurator",
    ROOT / "configs/airootfs/usr/local/bin/omarchy-install-dashboard",
)
OMARCHY_CANDIDATES = (
    Path(os.environ.get("OMARCHY_PATH", "/nonexistent")),
    Path("/omarchy-source"),
    ROOT.parent / "omarchy",
    Path("/usr/share/omarchy"),
)
TERMINUS = Path("/usr/share/kbd/consolefonts")
PLACEHOLDER = re.compile(r"%\d")
# What the installer draws besides catalog text: the logo, gum's borders and spinner.
UI_GLYPHS = "▀▄█╭╮╰╯─│▒▓•›…—"

sys.path.insert(0, str(SHARE))
sys.modules.setdefault("orchestrator.archinstall_adapter", types.ModuleType("orchestrator.archinstall_adapter"))

from orchestrator import phases_impl  # noqa: E402
from orchestrator.context import validate_language  # noqa: E402


# Catalogs only kmscon draws, with real fonts (i18n_needs_kmscon); the console
# font never has to carry them.
KMSCON_ONLY = re.compile(r"^(zh-[A-Z]{2}|ja|ko)$")


def columns(text):
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in text)


def catalogs():
    return {path.stem: json.loads(path.read_text()) for path in sorted(I18N.glob("*.json"))}


def omarchy_file(relative):
    for root in OMARCHY_CANDIDATES:
        if (root / relative).is_file():
            return root / relative
    return None


def form_language_functions():
    # Sourcing the whole configurator would start the installer.
    configurator = SOURCES[0].read_text()
    return "\n".join(re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", configurator, re.MULTILINE | re.DOTALL).group(0)
                     for name in ("language_default", "set_form_language"))


def console_font():
    spec = importlib.util.spec_from_file_location("console_font", SHARE / "console-font.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class CatalogTest(unittest.TestCase):
    def setUp(self):
        self.catalogs = catalogs()
        self.english = self.catalogs["en"]

    def test_translations_only_carry_english_keys_with_their_placeholders(self):
        # A missing key is allowed and shows in English, so a new string never waits on 35 translations.
        for code, catalog in self.catalogs.items():
            with self.subTest(code=code):
                self.assertLessEqual(set(catalog), set(self.english))
                for key, text in catalog.items():
                    self.assertEqual(sorted(PLACEHOLDER.findall(text)), sorted(PLACEHOLDER.findall(self.english[key])), key)

    def test_strings_fit_the_console_and_the_places_they_are_printed(self):
        for code, catalog in self.catalogs.items():
            for key, text in catalog.items():
                with self.subTest(code=code, key=key):
                    self.assertTrue(text.strip(), "empty")
                    self.assertNotRegex(text, r"[\t\n\\]", "tabs, newlines and backslashes do not survive @tsv")
                    self.assertLessEqual(len(text), max(80, len(self.english[key]) + 10))

    def test_tips_fit_the_progress_screen_without_truncation(self):
        # The dashboard cuts the tip line at the logo's 81 columns.
        for code, catalog in self.catalogs.items():
            line = catalog.get("progress.tipLine", self.english["progress.tipLine"])
            for key, tip in catalog.items():
                if key.startswith("progress.tip."):
                    with self.subTest(code=code, key=key):
                        self.assertLessEqual(columns(line.replace("%1", tip)), 80)

    def test_codes_are_omarchy_languages(self):
        registry = omarchy_file("default/i18n/locales.json")
        for code in self.catalogs:
            self.assertRegex(code, r"^[a-z]{2,3}(-[A-Z]{2})?$")
        if registry is None:
            self.skipTest("no Omarchy runtime to read the language registry from")
        self.assertLessEqual(set(self.catalogs), set(json.loads(registry.read_text())))

    def test_every_key_is_used_and_every_used_key_exists(self):
        used = set()
        for source in SOURCES:
            text = source.read_text()
            used |= set(re.findall(r"\bt ([a-z][A-Za-z]*(?:\.[A-Za-z]+)+)", text))
            used |= set(re.findall(r"^\s+(progress\.tip\.[A-Za-z]+)$", text, re.MULTILINE))
        self.assertEqual(used - set(self.english), set())
        self.assertEqual(set(self.english) - used, set())


class LanguageDefaultsTest(unittest.TestCase):
    def setUp(self):
        self.defaults = json.loads((SHARE / "language-defaults.json").read_text())

    def form_environment(self, *languages):
        steps = "".join(f'language={code}; set_form_language; env | grep "^OMARCHY_FORM_" | sort; echo --;' for code in languages)
        output = subprocess.run(
            ["bash", "-c", f'source "{SHARE}/i18n.sh"\n{form_language_functions()}\n{steps}'],
            env={"PATH": os.environ["PATH"], "LANGUAGE_DEFAULTS": str(SHARE / "language-defaults.json")},
            capture_output=True, text=True, check=True,
        ).stdout
        return [dict(line.split("=", 1) for line in block.strip().splitlines()) for block in output.split("--\n")[:-1]]

    def test_the_setup_form_gets_the_language_and_its_defaults(self):
        polish, arabic, english, unknown = self.form_environment("pl", "ar", "en", "xx")
        self.assertEqual(polish, {"OMARCHY_FORM_LANGUAGE": "pl", "OMARCHY_FORM_KEYBOARD_DEFAULT": "Polish",
                                  "OMARCHY_FORM_TIMEZONE_FALLBACK": "Europe/Warsaw"})
        # Picking again replaces the fallback. A language with no home country
        # falls back to UTC: with no fallback at all, an offline form opens
        # its timezone search, where Enter takes the first zone, Africa/Abidjan.
        # A script the console cannot draw keeps the form in English, as the
        # rest of the installer is, rather than drawing its headers as boxes.
        self.assertEqual(arabic, {"OMARCHY_FORM_LANGUAGE": "en", "OMARCHY_FORM_KEYBOARD_DEFAULT": "English (US)",
                                  "OMARCHY_FORM_TIMEZONE_FALLBACK": "UTC"})
        self.assertEqual(english["OMARCHY_FORM_TIMEZONE_FALLBACK"], "UTC")
        self.assertEqual(unknown["OMARCHY_FORM_KEYBOARD_DEFAULT"], "English (US)")
        self.assertEqual(unknown["OMARCHY_FORM_TIMEZONE_FALLBACK"], "UTC")

    def test_every_language_in_the_picker_has_defaults(self):
        self.assertLessEqual(set(catalogs()), set(self.defaults))
        registry = omarchy_file("default/i18n/locales.json")
        if registry is None:
            self.skipTest("no Omarchy runtime to read the language registry from")
        self.assertEqual(set(self.defaults), set(json.loads(registry.read_text())))

    def test_every_keyboard_is_a_row_of_the_setup_form(self):
        form = omarchy_file("install/provisioning/setup-form.sh")
        if form is None:
            self.skipTest("no Omarchy runtime to read the setup form from")
        rows = re.search(r"OMARCHY_KEYBOARD_LAYOUTS=\$'(.*?)'\n", form.read_text(), re.DOTALL).group(1).splitlines()
        labels = {row.split("|")[0] for row in rows}
        for code, defaults in self.defaults.items():
            with self.subTest(code=code):
                self.assertIn(defaults["keyboard"], labels)

    def test_every_timezone_is_a_zone_the_timezone_list_offers(self):
        # timedatectl list-timezones offers tzdata's zones and links, read the same way here.
        tzdata = Path("/usr/share/zoneinfo/tzdata.zi")
        if not tzdata.is_file():
            self.skipTest("tzdata is not installed")
        zones = set()
        for line in tzdata.read_text().splitlines():
            fields = line.split()
            if fields[:1] == ["Z"]:
                zones.add(fields[1])
            elif fields[:1] == ["L"]:
                zones.add(fields[2])
        for code, defaults in self.defaults.items():
            if "timezone" in defaults:
                with self.subTest(code=code):
                    self.assertIn(defaults["timezone"], zones)


class SharedFormTranslationTest(unittest.TestCase):
    def test_real_shared_form_follows_the_active_console(self):
        form = omarchy_file("install/provisioning/setup-form.sh")
        if form is None:
            if os.environ.get("CI"):
                self.fail("CI must provide the real shared form through OMARCHY_PATH")
            self.skipTest("set OMARCHY_PATH to an Omarchy checkout to test the shared form")
        runtime = form.parents[2]
        registry = json.loads((runtime / "default/i18n/locales.json").read_text())
        defaults = json.loads((SHARE / "language-defaults.json").read_text())
        supported = set(catalogs())
        translations = {code: json.loads((runtime / f"default/i18n/{code}/cli.json").read_text())
                        for code in supported}
        english = translations["en"]
        keys = sorted(key for key in english if key.startswith("setupForm."))
        self.assertTrue(keys, "the runtime must contain the shared form's English catalog")
        for code in ("pl", "ja", "ko", "zh-CN", "zh-TW"):
            self.assertNotEqual(translations[code]["setupForm.usernamePrompt"], english["setupForm.usernamePrompt"])

        # Switch back to a translated language after each selection to catch
        # stale text or defaults when going back through the language picker.
        languages = [code for choice in sorted(registry) for code in (choice, "pl")]
        script = f'''
set -e
source "{SHARE}/i18n.sh"
{form_language_functions()}
source "$OMARCHY_PATH/install/provisioning/setup-form.sh"
for language in "$@"; do
  set_form_language
  printf '%s\\0' "$language" "$OMARCHY_FORM_LANGUAGE" "$OMARCHY_FORM_KEYBOARD_DEFAULT" "$OMARCHY_FORM_TIMEZONE_FALLBACK"
  for key in {" ".join(keys)}; do
    printf '%s\\0' "$(omarchy_form_text "$key")"
  done
done
'''
        for kmscon in (False, True):
            with self.subTest(kmscon=kmscon):
                result = subprocess.run(
                    ["bash", "-c", script, "shared-form", *languages],
                    env={"PATH": os.environ["PATH"], "LANG": "C.UTF-8", "OMARCHY_PATH": str(runtime),
                         "OMARCHY_FORM_DEFAULTS": "/nonexistent/form-defaults",
                         "LANGUAGE_DEFAULTS": str(SHARE / "language-defaults.json"),
                         **({"OMARCHY_KMSCON": "1"} if kmscon else {})},
                    capture_output=True, text=True, check=True,
                )
                values = result.stdout.split("\0")
                self.assertEqual(values.pop(), "")
                width = 4 + len(keys)
                self.assertEqual(len(values), len(languages) * width)
                for index, code in enumerate(languages):
                    with self.subTest(kmscon=kmscon, code=code, selection=index):
                        chosen, effective, keyboard, timezone, *texts = values[index * width:(index + 1) * width]
                        expected = code if code in supported and (kmscon or not KMSCON_ONLY.match(code)) else "en"
                        self.assertEqual(chosen, code, "fallback must not overwrite the installed-system language")
                        self.assertEqual(effective, expected)
                        self.assertEqual(keyboard, defaults[code]["keyboard"])
                        self.assertEqual(timezone, defaults[code].get("timezone", "UTC"))
                        self.assertEqual(texts, [translations[expected].get(key, english[key]) for key in keys])


class LanguagePickerTest(unittest.TestCase):
    def picker(self, responses, initial="en", visits=1, confirm_status=0):
        # Exercise the real form without starting the rest of the installer.
        configurator = SOURCES[0].read_text()
        functions = "\n".join(re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", configurator, re.MULTILINE | re.DOTALL).group(0)
                              for name in ("language_default", "set_form_language", "language_label", "language_rows", "language_form"))
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / "i18n").mkdir()
            for code in ("en", "pl", "de"):
                (work / "i18n" / f"{code}.json").write_text("{}")
            (work / "locales.json").write_text(json.dumps({
                "pl": {"name": "Polski", "englishName": "Polish"},
                "zh-CN": {"name": "简体中文", "englishName": "Chinese (Simplified)"},
                "de": {"name": "Deutsch", "englishName": "German"},
                "en": {"name": "English", "englishName": "English"},
            }))
            (work / "responses").write_text("".join(f"{status}|{choice}\n" for status, choice in responses))
            script = r"""
source "$I18N_HELPERS"
preset_language=""
language=$INITIAL_LANGUAGE
defer_provisioning=false
OMARCHY_FORM_SIGNAL=130
clear_logo() { :; }
say() { :; }
confirm_prepare_for_another_owner() { return "$CONFIRM_STATUS"; }
gum() {
  local call status reply
  printf '%s\n' "$*" >> "$PICKER_WORK/calls"
  call=$(wc -l < "$PICKER_WORK/calls")
  cat > "$PICKER_WORK/input.$call"
  IFS='|' read -r status reply < "$PICKER_WORK/responses" || exit 99
  sed -i '1d' "$PICKER_WORK/responses"
  [[ $reply != :first: ]] || reply=$(head -n1 "$PICKER_WORK/input.$call")
  printf '%s' "$reply"
  return "$status"
}
""" + functions + r"""
for ((visit=0; visit<VISITS; visit++)); do language_form; done
jq -n --arg language "$language" --arg deferred "$defer_provisioning" \
  --arg formLanguage "${OMARCHY_FORM_LANGUAGE:-}" \
  --arg keyboard "${OMARCHY_FORM_KEYBOARD_DEFAULT:-}" \
  --arg timezone "${OMARCHY_FORM_TIMEZONE_FALLBACK:-}" \
  '{language: $language, deferred: $deferred, formLanguage: $formLanguage, keyboard: $keyboard, timezone: $timezone}'
"""
            result = subprocess.run(
                ["bash", "-c", script], capture_output=True, text=True, check=True, timeout=10,
                env={"PATH": os.environ["PATH"], "PICKER_WORK": str(work), "INITIAL_LANGUAGE": initial,
                     "VISITS": str(visits), "CONFIRM_STATUS": str(confirm_status),
                     "I18N_HELPERS": str(SHARE / "i18n.sh"), "OMARCHY_ISO_I18N_DIR": str(work / "i18n"),
                     "LANGUAGES_JSON": str(work / "locales.json"), "LANGUAGE_DEFAULTS": str(SHARE / "language-defaults.json")},
            )
            calls = (work / "calls").read_text().splitlines()
            inputs = [(work / f"input.{number}").read_text().splitlines() for number in range(1, len(calls) + 1)]
            return json.loads(result.stdout), calls, inputs

    def test_a_visible_label_sets_the_language_code_and_defaults(self):
        result, calls, inputs = self.picker([(0, "Polski")])
        self.assertEqual(result, {"language": "pl", "deferred": "false", "formLanguage": "pl",
                                  "keyboard": "Polish", "timezone": "Europe/Warsaw"})
        self.assertTrue(calls[0].startswith("filter "))
        self.assertNotIn("--selected", calls[0])
        self.assertNotIn("--value", calls[0])
        self.assertEqual(inputs[0][0], "English")
        self.assertIn("Polski", inputs[0])
        self.assertTrue(all("\t" not in label for label in inputs[0]))

    def test_returning_to_the_picker_keeps_the_previous_language_as_default(self):
        result, _, inputs = self.picker([(0, "Polski"), (0, ":first:")], visits=2)
        self.assertEqual(inputs[1][0], "Polski")
        self.assertEqual(result["language"], "pl")

    def test_a_new_selection_replaces_the_previous_default(self):
        result, _, inputs = self.picker([(0, "Deutsch")], initial="pl")
        self.assertEqual(inputs[0][0], "Polski")
        self.assertEqual(result["language"], "de")

    def test_an_english_fallback_label_still_maps_to_its_language_code(self):
        result, _, inputs = self.picker([(0, "Chinese (Simplified)")])
        self.assertIn("Chinese (Simplified)", inputs[0])
        self.assertNotIn("简体中文", inputs[0])
        self.assertEqual(result["language"], "zh-CN")

    def test_an_empty_or_cancelled_selection_reopens_the_picker(self):
        for status in (0, 1, 130):
            with self.subTest(status=status):
                result, calls, _ = self.picker([(status, ""), (0, "Polski")], confirm_status=1)
                self.assertEqual(len(calls), 2)
                self.assertEqual(result["language"], "pl")
                self.assertEqual(result["deferred"], "false")

    def test_an_unmatched_label_reopens_the_picker(self):
        result, calls, _ = self.picker([(0, "Not A Language"), (0, "Polski")])
        self.assertEqual(len(calls), 2)
        self.assertEqual(result["language"], "pl")

    def test_ctrl_c_can_defer_provisioning_without_changing_the_language(self):
        result, calls, _ = self.picker([(130, "")], initial="pl")
        self.assertEqual(len(calls), 1)
        self.assertEqual(result["language"], "pl")
        self.assertEqual(result["deferred"], "true")

    def test_real_language_labels_are_unique_and_safe_for_lookup(self):
        registry = omarchy_file("default/i18n/locales.json")
        if registry is None:
            self.skipTest("no Omarchy runtime to read the language registry from")
        function = re.search(r"^language_rows\(\) \{\n.*?^\}\n", SOURCES[0].read_text(), re.MULTILINE | re.DOTALL).group(0)
        for kmscon in ("0", "1"):
            with self.subTest(kmscon=kmscon):
                result = subprocess.run(
                    ["bash", "-c", f'source "$I18N_HELPERS"\n{function}\nlanguage=en; language_rows'],
                    capture_output=True, text=True, check=True,
                    env={"PATH": os.environ["PATH"], "I18N_HELPERS": str(SHARE / "i18n.sh"),
                         "OMARCHY_KMSCON": kmscon, "LANGUAGES_JSON": str(registry),
                         "OMARCHY_ISO_I18N_DIR": str(I18N)},
                )
                rows = [line.split("\t") for line in result.stdout.splitlines()]
                self.assertEqual(len(rows), len(json.loads(registry.read_text())))
                for row in rows:
                    self.assertEqual(len(row), 2)
                labels = [row[0] for row in rows]
                self.assertEqual(len(labels), len(set(labels)))
                for label in labels:
                    self.assertTrue(label.strip())
                    self.assertNotRegex(label, r"[\t\n\\]")


class ConsoleFontTest(unittest.TestCase):
    def test_the_live_console_font_draws_every_translated_string(self):
        registry = omarchy_file("default/i18n/locales.json")
        names = json.loads(registry.read_text()) if registry else {}
        module = console_font()
        for size in ("16", "32"):
            source = TERMINUS / f"ter-v{size}b.psf.gz"
            if not source.is_file():
                self.skipTest("terminus-font is not installed")
            import gzip

            width, height, glyphs, table = module.read_font(gzip.decompress(source.read_bytes()))
            module.patch(width, height, glyphs, table)
            drawable = {codepoint for codepoints in table for codepoint in codepoints}
            for code, catalog in catalogs().items():
                if KMSCON_ONLY.match(code):
                    continue
                text = "".join(catalog.values()) + names.get(code, {}).get("name", "") + UI_GLYPHS
                missing = sorted({c for c in text if ord(c) > 0x7E and ord(c) not in drawable})
                with self.subTest(size=size, code=code):
                    self.assertEqual(missing, [])

    def test_cyrillic_ve_de_and_i_take_their_russian_forms(self):
        module = console_font()
        import gzip

        for size in ("16", "32"):
            source = TERMINUS / f"ter-v{size}b.psf.gz"
            if not source.is_file():
                self.skipTest("terminus-font is not installed")
            width, height, glyphs, table = module.read_font(gzip.decompress(source.read_bytes()))
            module.patch(width, height, glyphs, table)
            row_bytes = (width + 7) // 8

            def glyph_of(char):
                return glyphs[next(i for i, codepoints in enumerate(table) if ord(char) in codepoints)]

            def inked(char):
                glyph = glyph_of(char)
                return [any(glyph[row * row_bytes:(row + 1) * row_bytes]) for row in range(height)]

            def rows(char):
                ink = inked(char)
                return ink.index(True), len(ink) - 1 - ink[::-1].index(True)

            with self.subTest(size=size):
                # в is a lowercase letter: as tall as а, not as В.
                self.assertEqual(rows("в")[0], rows("а")[0])
                self.assertLess(rows("В")[0], rows("в")[0])
                # д's foot reaches below the baseline, as у's tail does.
                self.assertGreater(rows("д")[1], rows("а")[1])
                # и has its diagonal, so it doesn't read as u.
                self.assertNotEqual(glyph_of("и"), glyph_of("u"))

    def test_patch_redraws_only_its_own_glyphs(self):
        module = console_font()
        import gzip

        for size in ("16", "32"):
            source = TERMINUS / f"ter-v{size}b.psf.gz"
            if not source.is_file():
                self.skipTest("terminus-font is not installed")
            width, height, glyphs, table = module.read_font(gzip.decompress(source.read_bytes()))
            original = list(glyphs)
            try:
                module.patch(width, height, glyphs, table)
            except ValueError as error:
                self.fail(error)
            redrawn = {codepoint for index, glyph in enumerate(glyphs) if glyph != original[index]
                       for codepoint in table[index]}

            with self.subTest(size=size):
                self.assertEqual({len(glyph) for glyph in glyphs}, {len(original[0])})
                expected = {module.UPPER_HALF, module.LOWER_HALF} | set(module.RUSSIAN_FORMS[(width, height)])
                self.assertEqual(redrawn, expected)

    def test_half_blocks_fill_the_top_or_bottom_half_of_the_cell(self):
        module = console_font()
        upper = module.half_block(16, 32, True)
        self.assertEqual(upper[:2], b"\xff\xff")
        self.assertEqual(upper[-2:], b"\x00\x00")
        self.assertEqual(module.half_block(8, 16, False)[:8], bytes(8))


class ShellLookupTest(unittest.TestCase):
    def lookup(self, script, catalogs_dir):
        return subprocess.run(
            ["bash", "-c", f'source "{SHARE}/i18n.sh"; {script}'],
            env={**os.environ, "OMARCHY_ISO_I18N_DIR": str(catalogs_dir)},
            capture_output=True, text=True, check=True,
        ).stdout

    def test_placeholders_and_english_fallback(self):
        with tempfile.TemporaryDirectory() as directory:
            directory = Path(directory)
            (directory / "en.json").write_text(json.dumps({"a.b": "Disk %1 has %2", "a.only": "English only"}))
            (directory / "da.json").write_text(json.dumps({"a.b": "%2 på %1 & mere"}))
            self.assertEqual(self.lookup('i18n_load da; t a.b /dev/sda 32GB', directory), "32GB på /dev/sda & mere")
            self.assertEqual(self.lookup('i18n_load da; t a.only', directory), "English only")
            self.assertEqual(self.lookup('i18n_load ../da; t a.b x y', directory), "Disk x has y")


class KmsconLanguageTest(unittest.TestCase):
    def shell(self, script, **env):
        return subprocess.run(
            ["bash", "-c", f'source "{SHARE}/i18n.sh"; {script}'],
            env={"PATH": os.environ["PATH"], "LANG": "C.UTF-8", **env},
            capture_output=True, text=True, check=True,
        ).stdout

    def test_cjk_speaks_only_inside_kmscon(self):
        # On the Linux console CJK would be boxes, so the installer stays English there.
        for code, reboot in (("zh-CN", "立即重启"), ("zh-TW", "立即重啟"), ("ja", "今すぐ再起動"), ("ko", "지금 다시 시작")):
            with self.subTest(code=code):
                script = f"i18n_load {code}; t finish.reboot"
                self.assertEqual(self.shell(script), "Reboot Now")
                self.assertEqual(self.shell(script, OMARCHY_KMSCON="1"), reboot)
        self.assertEqual(self.shell("i18n_load de; t common.yes"), "Ja")

    def test_display_width_counts_cjk_as_two_columns(self):
        # Centering uses it: by characters, Chinese lands half its width too far right.
        self.assertEqual(self.shell('display_width "Omarchy 安装完成，用时 1m"'), "25")
        self.assertEqual(self.shell('display_width "abc…—·"'), "6")
        self.assertEqual(self.shell('display_width "今すぐ再起動 OK"'), "15")
        self.assertEqual(self.shell('display_width "지금 다시 시작"'), "14")
        # Icon-font glyphs (private use area) stay one column wide.
        self.assertEqual(self.shell('display_width "\ue900ab"'), "3")

    def test_a_kmscon_relaunch_resumes_after_the_keyboard_step(self):
        # kmscon is relaunched for the layout and Han forms the keyboard step
        # ends with, and the stages before it are not run again.
        configurator = (ROOT / "configs/airootfs/root/configurator").read_text()
        self.assertEqual(re.findall(r"^\s*switch_to_kmscon (\S+)$", configurator, re.MULTILINE), ["user"])
        self.assertRegex(configurator, r"if \[\[ -z \$resume_stage \]\]; then\n(?:.*\n)*?\s+\$defer_provisioning \|\| keyboard_form\nfi")

    def test_declining_the_summary_starts_over_from_the_language(self):
        # The summary lists the language, so "No, change it" has to offer it
        # again, ahead of the keyboard and the account. user_step as the
        # configurator defines it, with each screen stubbed to record its turn
        # and gum declining the summary once.
        configurator = (ROOT / "configs/airootfs/root/configurator").read_text()
        user_step = re.search(r"^user_step\(\) \{\n.*?^\}$", configurator, re.MULTILINE | re.DOTALL).group(0)
        with tempfile.TemporaryDirectory() as directory:
            stubs = Path(directory)
            (stubs / "gum").write_text(
                "#!/bin/bash\n"
                'if [[ $1 == table ]]; then cat >/dev/null; echo summary; exit 0; fi\n'
                f'[[ -e {stubs}/declined ]] && exit 0; touch {stubs}/declined; exit 1\n'
            )
            (stubs / "gum").chmod(0o755)
            script = f"""
                set -euo pipefail
                PATH={stubs}:$PATH
                preset_language="" preset_keyboard="" preset_timezone="" PADDING_LEFT_SPACES=""
                language=en keyboard=us keyboard_label="" timezone=UTC username=dhh password=secret
                defer_provisioning=false OMARCHY_FORM_BACK=1
                t() {{ :; }}; language_label() {{ :; }}; abort() {{ exit 9; }}
                language_form() {{ echo language; }}; keyboard_form() {{ echo keyboard; }}; user_form() {{ echo account; }}
                {user_step}
                user_step
            """
            result = subprocess.run(["bash", "-c", script], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.split(), ["account", "summary", "language", "keyboard", "account", "summary"])

    def test_only_the_language_screen_picks_the_language(self):
        # The language goes to the installed system, so nothing after the
        # summary the user confirmed (a timezone, say) may change it. It starts
        # as English, or as the language a preset ISO names.
        configurator = (ROOT / "configs/airootfs/root/configurator").read_text()
        assignments = re.findall(r"^\s*language=.*$", configurator, re.MULTILINE)
        self.assertEqual([line.strip() for line in assignments], ["language=${preset_language:-en}", "language=$choice"])


class ConsoleFontLoadTest(unittest.TestCase):
    def test_a_failing_font_probe_never_stops_a_strict_caller(self):
        with tempfile.TemporaryDirectory() as directory:
            stubs = Path(directory)
            for tool in ("showconsolefont", "setfont", "python3"):
                (stubs / tool).write_text("#!/bin/bash\nexit 1\n")
                (stubs / tool).chmod(0o755)
            result = subprocess.run(
                ["bash", "-c", f'set -euo pipefail; source "{SHARE}/i18n.sh"; i18n_console_font /dev/tty1; echo survived'],
                env={**os.environ, "PATH": f"{stubs}:{os.environ['PATH']}", "OMARCHY_ISO_CONSOLE_FONT": f"{stubs}/run/console.psf"},
                capture_output=True, text=True,
            )
            self.assertEqual(result.stdout, "survived\n", result.stderr)

    def run_with_runtime_font(self, routine):
        # i18n.sh as the ISO lays it out: beside the runtime's console-font.sh
        # when the bundled runtime ships one.
        with tempfile.TemporaryDirectory() as directory:
            share = Path(directory)
            shutil.copy(SHARE / "i18n.sh", share / "i18n.sh")
            (share / "console-font.sh").write_text(f"omarchy_console_font() {{ {routine}; }}\n")
            for tool in ("showconsolefont", "setfont", "python3"):
                (share / tool).write_text(f'#!/bin/bash\necho {tool} >>"{share}/own-path"\nexit 1\n')
                (share / tool).chmod(0o755)
            result = subprocess.run(
                ["bash", "-c", f'set -euo pipefail; source "{share}/i18n.sh"; i18n_console_font /dev/tty1; echo survived'],
                env={**os.environ, "PATH": f"{share}:{os.environ['PATH']}", "OMARCHY_ISO_CONSOLE_FONT": f"{share}/run/console.psf"},
                capture_output=True, text=True,
            )
            asked = (share / "asked").read_text() if (share / "asked").exists() else ""
            return result, asked, (share / "own-path").exists()

    def test_the_bundled_runtimes_font_routine_is_the_one_used(self):
        result, asked, own_path = self.run_with_runtime_font('echo "$1" >"$(dirname "${BASH_SOURCE[0]}")/asked"')
        self.assertEqual(result.stdout, "survived\n", result.stderr)
        self.assertEqual(asked, "/dev/tty1\n")
        self.assertFalse(own_path, "the installer built its own font beside the runtime's")

    def test_the_runtimes_font_routine_failing_never_stops_a_strict_caller(self):
        result, _, own_path = self.run_with_runtime_font("return 1")
        self.assertEqual(result.stdout, "survived\n", result.stderr)
        self.assertFalse(own_path)


class PresetTest(unittest.TestCase):
    """Every presets/<code>.json answers only what the installer can take: a
    language of the registry, a keyboard of the setup form's list, a timezone
    the list offers, and a region the runtime has a profile for."""

    def setUp(self):
        self.presets = {path.stem: json.loads(path.read_text()) for path in sorted((ROOT / "presets").glob("*.json"))}

    def each(self, field):
        return [(code, preset[field]) for code, preset in self.presets.items() if field in preset]

    def test_a_preset_sets_only_what_the_installer_takes(self):
        self.assertIn("cn", self.presets)
        for code, preset in self.presets.items():
            with self.subTest(code=code):
                self.assertRegex(code, r"^[a-z]{2}$")
                self.assertLessEqual(set(preset), {"language", "keyboard", "timezone", "region"})

    def test_the_language_is_one_the_installer_offers(self):
        languages = set(json.loads((SHARE / "language-defaults.json").read_text()))
        for code, language in self.each("language"):
            with self.subTest(code=code):
                self.assertIn(language, languages)

    def test_the_keyboard_is_a_row_of_the_setup_form(self):
        form = omarchy_file("install/provisioning/setup-form.sh")
        if form is None:
            self.skipTest("no Omarchy runtime to read the setup form from")
        rows = re.search(r"OMARCHY_KEYBOARD_LAYOUTS=\$'(.*?)'\n", form.read_text(), re.DOTALL).group(1).splitlines()
        labels = {row.split("|")[0] for row in rows}
        for code, keyboard in self.each("keyboard"):
            with self.subTest(code=code):
                self.assertIn(keyboard, labels)

    def test_the_timezone_is_a_zone(self):
        for code, timezone in self.each("timezone"):
            with self.subTest(code=code):
                self.assertTrue(Path("/usr/share/zoneinfo", timezone).is_file(), timezone)

    def test_the_region_is_a_profile_of_the_runtime(self):
        apply = omarchy_file("bin/omarchy-apply-pacman")
        if apply is None:
            self.skipTest("no Omarchy runtime with region profiles")
        for code, region in self.each("region"):
            with self.subTest(code=code):
                self.assertTrue((apply.parents[1] / "default/regions" / region / "pacman").is_dir(), region)

    def test_the_summary_leaves_out_what_the_preset_answered(self):
        # The block that prints the summary, run as the configurator runs it,
        # in a loop it can leave, with gum table standing in as cat.
        configurator = SOURCES[0].read_text()
        block = re.search(r"^ +# The answers the user gave.*?\| gum table[^\n]*\n", configurator, re.MULTILINE | re.DOTALL).group(0)

        def rows(set="", **preset):
            setup = set + "".join(f"preset_{name}={value!r}; " for name, value in preset.items())
            return subprocess.run(
                ["bash", "-c", f"source {SHARE / 'i18n.sh'}; i18n_load en; gum() {{ cat; }}; language_label() {{ printf %s \"$1\"; }}\n"
                 f"language=da keyboard=dk-latin1 timezone=Europe/Copenhagen username=u password=p hostname=h {setup}\n"
                 f"while true; do\n{block}\nbreak\ndone"],
                capture_output=True, text=True, check=True,
            ).stdout.splitlines()

        everything = rows()
        self.assertEqual([row.split("\t")[0] for row in everything],
                         ["Field", "Language", "Keyboard", "Timezone", "Username", "Password"])
        self.assertIn("Keyboard\tChinese (Simplified, Pinyin)",
                      rows(set="keyboard_label='Chinese (Simplified, Pinyin)'; "), "a layout keeps its comma")
        self.assertEqual(rows(language="da", keyboard="Danish", timezone="Europe/Copenhagen"), [],
                         "a username and password alone are not reviewed")
        preset = rows(language="da", keyboard="Danish")
        self.assertEqual([row.split("\t")[0] for row in preset], ["Field", "Timezone", "Username", "Password"])


class LanguageMarkerTest(unittest.TestCase):
    def marker(self, language):
        with tempfile.TemporaryDirectory() as directory:
            ctx = types.SimpleNamespace(target=Path(directory), omarchy_install={"language": language})
            phases_impl._write_language_marker(ctx)
            marker = Path(directory) / "etc/omarchy/language"
            return marker.read_text() if marker.exists() else None

    def test_a_chosen_language_reaches_the_target_and_english_writes_nothing(self):
        self.assertEqual(self.marker("da"), "da\n")
        self.assertEqual(self.marker("zh-CN"), "zh-CN\n")
        self.assertIsNone(self.marker("en"))
        self.assertIsNone(self.marker(None))

    def test_only_registry_codes_are_accepted(self):
        with tempfile.TemporaryDirectory() as directory:
            registry = Path(directory) / "locales.json"
            registry.write_text(json.dumps({"en": {}, "da": {}, "zh-CN": {}}))
            for code in ("da", "zh-CN", "", None):
                validate_language(code, registry)
            for code in ("xx", "../da", "da\n", 7):
                with self.subTest(code=code), self.assertRaises(RuntimeError):
                    validate_language(code, registry)

    def test_without_a_registry_only_english_is_accepted(self):
        missing = Path("/nonexistent/locales.json")
        validate_language("en", missing)
        with self.assertRaises(RuntimeError):
            validate_language("da", missing)


if __name__ == "__main__":
    unittest.main()
