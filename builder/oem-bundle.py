#!/usr/bin/python
"""Check an OEM's bundle and lay it out for the ISO build.

Usage: oem-bundle.py <output-dir> --config oem.json

The config names the agreement first-boot setup asks a machine's owner to accept:

    {
      "name": "Acme Computers",
      "eula": {"title": "Acme Computers License Agreement", "file": "eula.txt"}
    }

Only the title is optional, and paths are relative to the config.

Setup can be drawn on the Linux console, in a 512-glyph font, so the text is
checked here against what that console can draw: a mistake stops the build, not
a machine's first boot. The output is what the installer reads from
/usr/share/omarchy-iso/oem: oem.json (name, eula_title) and eula.txt.
"""

from __future__ import annotations

import argparse
import json
import sys
import unicodedata
from pathlib import Path

# The column setup is laid out in, which is the Omarchy logo's width.
COLUMN = 81
NAME_MAX = 60

# Every character the console font draws: Terminus (ter-v16b and ter-v32b, the
# same 512 glyphs) as console-font.py patches it. Latin, Greek and Cyrillic
# with their punctuation; CJK, Arabic, Hebrew, the Indic scripts, Thai and
# Vietnamese are beyond it. test_oem_bundle.py holds this to the font itself.
CONSOLE_GLYPHS = (
    "0020-007E 00A0-0107 010C-0113 0116-011B 011E-011F 0122-0123 0127-012B 012E-0131 0136-0148 014A-014D "
    "0150-015B 015E-0165 0168-016B 016E-0175 0178-017E 0186 018F-0190 0192 019D 0218-021B 0232-0233 0254 "
    "0259 025B 0272 02BB-02BD 02C6-02C7 02D8-02D9 02DB-02DD 0301-0303 0306 030C 0384-0386 0388-038A 038C "
    "038E-03A1 03A3-03CE 03F2-03F4 0400-045F 0490-0493 0496-049D 04A0-04A3 04AA-04AB 04AE-04B3 04B6-04BB "
    "04C0 04CF-04D5 04D8-04D9 04E2-04E3 04E6-04E9 04EE-04F1 1EBD 1EF9 2000-200A 2010-2015 2018-201A "
    "201C-201E 2020-2022 2026 202F-2030 2039-203A 207F 20AC 210E-210F 2116 2122 2126 2190-2193 2205-2206 "
    "2208 220A 2212 2219-221A 221E 2229 2248 2261 2264-2265 2310 2320-2321 2500-2503 250C 2510 2514 2518 "
    "251C 2524 252C 2534 253C 256A 256C-2570 2580 2584 2588 2591-2593 25A0 25B2 25B6 25BA 25BC 25C0 25C4 "
    "25C6 2666 2713"
)
CONSOLE_TEXT = {
    chr(codepoint)
    for first, _, last in (span.partition("-") for span in CONSOLE_GLYPHS.split())
    for codepoint in range(int(first, 16), int(last or first, 16) + 1)
}

CONFIG_KEYS = {"name", "eula"}
EULA_KEYS = {"title", "file"}


class BundleError(Exception):
    pass


def undrawable(text: str) -> str | None:
    """The first character the setup console cannot show, if any."""
    return next((char for char in text if char not in CONSOLE_TEXT), None)


def describe(char: str) -> str:
    name = unicodedata.name(char, "")
    shown = f"'{char}'" if char.isprintable() else repr(char)
    return f"{shown} (U+{ord(char):04X}{' ' + name if name else ''})"


def one_line(config: dict, key: str, where: str, limit: int) -> str | None:
    if key not in config:
        return None
    value = config[key]
    if not isinstance(value, str) or not value.strip():
        raise BundleError(f"{where}: \"{key}\" must be a line of text")
    value = value.strip()
    if (char := undrawable(value)) is not None:
        raise BundleError(f"{where}: \"{key}\" has {describe(char)}, which the setup console cannot draw")
    if len(value) > limit:
        raise BundleError(f"{where}: \"{key}\" is {len(value)} characters; the limit is {limit}")
    return value


def read_text(path: Path, what: str) -> str:
    if not path.is_file():
        raise BundleError(f"{what} not found at {path}")
    try:
        return path.read_text(encoding="utf-8")
    except UnicodeDecodeError as error:
        raise BundleError(f"{path}: {what} must be UTF-8 text ({error.reason} at byte {error.start})") from error


def check_eula(path: Path) -> str:
    text = read_text(path, "the agreement").replace("\r\n", "\n").replace("\r", "\n")
    rows = [row.rstrip() for row in text.expandtabs(4).split("\n")]
    while rows and not rows[-1]:
        rows.pop()
    while rows and not rows[0]:
        rows.pop(0)
    if not rows:
        raise BundleError(f"{path}: the agreement is empty")
    for number, row in enumerate(rows, 1):
        if (char := undrawable(row)) is not None:
            raise BundleError(
                f"{path}: line {number} has {describe(char)}. The setup console draws Latin, Greek and "
                "Cyrillic text; an agreement in another script cannot be shown there"
            )
    return "\n".join(rows) + "\n"


def check_config(path: Path) -> tuple[dict, dict[str, str]]:
    """The config as the installed system reads it, and the text files beside it."""
    where = path.name
    try:
        config = json.loads(read_text(path, "the OEM config"))
    except json.JSONDecodeError as error:
        raise BundleError(f"{path}: not JSON: {error}") from error
    if not isinstance(config, dict):
        raise BundleError(f"{where}: must be a JSON object")
    if unknown := sorted(set(config) - CONFIG_KEYS):
        raise BundleError(f"{where}: unknown key \"{unknown[0]}\"; it takes {', '.join(sorted(CONFIG_KEYS))}")

    staged: dict = {}
    files: dict[str, str] = {}
    if (name := one_line(config, "name", where, NAME_MAX)) is None:
        raise BundleError(f"{where}: \"name\" is required")
    staged["name"] = name

    if "eula" not in config:
        raise BundleError(f"{where}: \"eula\" is required")
    eula = config["eula"]
    if not isinstance(eula, dict):
        raise BundleError(f"{where}: \"eula\" must be an object with a \"file\" and an optional \"title\"")
    if unknown := sorted(set(eula) - EULA_KEYS):
        raise BundleError(f"{where}: unknown key \"{unknown[0]}\" in \"eula\"; it takes {', '.join(sorted(EULA_KEYS))}")
    if not isinstance(eula.get("file"), str) or not eula["file"]:
        raise BundleError(f"{where}: \"eula\" needs a \"file\", the path of the agreement's text")
    if (title := one_line(eula, "title", f"{where} eula", COLUMN)) is not None:
        staged["eula_title"] = title
    files["eula.txt"] = check_eula(path.parent / eula["file"])

    return staged, files


def stage(output: Path, config: Path) -> None:
    staged, files = check_config(config)
    output.mkdir(parents=True, exist_ok=True)
    (output / "oem.json").write_text(json.dumps(staged, indent=2, ensure_ascii=False, sort_keys=True) + "\n", encoding="utf-8")
    for name, text in files.items():
        (output / name).write_text(text, encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description="Check an OEM's bundle and lay it out for the ISO build.")
    parser.add_argument("output", type=Path)
    parser.add_argument("--config", type=Path, required=True)
    args = parser.parse_args()
    try:
        stage(args.output, args.config)
    except BundleError as error:
        print(f"Error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
