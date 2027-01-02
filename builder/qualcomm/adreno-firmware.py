#!/usr/bin/env python3
"""Collect shared Adreno GPU microcode for the Qualcomm pre-built UKI.

Merges the default shared Adreno firmware list with any additional
``qcom/(a|gen)<id>_<name>.(fw|bin)`` microcode referenced by Omarchy's
Qualcomm mkinitcpio hardware scripts under a rootfs. Board-specific blobs
(DSP ``.mbn``, Wi-Fi ``board.bin``, audio topologies) are intentionally
excluded so the shared UKI stays small and board-neutral.
"""

from collections.abc import Iterable
import pathlib
import re
import sys

ADRENO_FIRMWARE_RE = re.compile(r"^qcom/(?:a|gen)[0-9]+_[a-z0-9_]+\.(?:fw|bin)$")
FOR_FIRMWARE_RE = re.compile(r"\bfor\s+firmware\s+in\s+([^;\n]+)(?:;|\s*\n\s*do\b)")


def extract_adreno_firmware(script_text: str) -> set[str]:
    """Return shared Adreno GPU microcode paths referenced in a shell script."""
    uncommented = "\n".join(line.split("#", 1)[0] for line in script_text.splitlines())
    joined = re.sub(r"\\\n", " ", uncommented)
    found: set[str] = set()
    for match in FOR_FIRMWARE_RE.finditer(joined):
        for tok in match.group(1).split():
            tok = tok.strip("'\"")
            if ADRENO_FIRMWARE_RE.fullmatch(tok):
                found.add(tok)
    return found


def collect_adreno_firmware(root: pathlib.Path, defaults: Iterable[str] = ()) -> list[str]:
    """Return sorted shared Adreno firmware names from defaults and root's hardware scripts."""
    firmware = {fw for fw in defaults if fw}
    hw_dir = root / "usr" / "share" / "omarchy" / "install" / "hardware"
    if hw_dir.is_dir():
        for script in sorted(hw_dir.rglob("*.sh")):
            text = script.read_text(errors="ignore")
            if "omarchy-hw-aarch64-qualcomm" not in text or "mkinitcpio" not in text:
                continue
            firmware.update(extract_adreno_firmware(text))
    return sorted(firmware)


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if not args:
        print("usage: adreno-firmware.py <rootfs> [default-firmware ...]", file=sys.stderr)
        return 2
    for fw in collect_adreno_firmware(pathlib.Path(args[0]), args[1:]):
        print(fw)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
