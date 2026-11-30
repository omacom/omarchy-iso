"""Detect boot-splash display scales from live KMS EDID for simpledrm boots.

Pre-built generic UKIs omit the kms hook so they stay below Limine's 128 MiB
ceiling, so a fresh install's LUKS prompt draws on the firmware framebuffer
(simpledrm). simpledrm reports no EDID physical dimensions, causing sway's
compute_default_scale to pick scale 1 even on HiDPI panels whose native KMS
driver (and Hyprland's startup cover) use scale 2.

During installation the live ISO already has the native KMS driver loaded, so
we can read each connected display's real EDID, apply sway's exact
compute_default_scale formula, and stage mode-keyed scale hints (e.g.
"2880x1920=2") in <ESP>/loader/credentials/omarchy-splash-scale.cred for
systemd-stub to hand to the initramfs. omarchy-splash applies the hints only
when drawing on a firmware framebuffer.
"""

from __future__ import annotations

import os
import re
from pathlib import Path

CREDENTIAL_RELPATH = Path("loader") / "credentials" / "omarchy-splash-scale.cred"

_EDID_HEADER = b"\x00\xff\xff\xff\xff\xff\xff\x00"
_FIRMWARE_DRIVERS = frozenset({"simple-framebuffer", "efi-framebuffer", "vesa-framebuffer"})
_INTERNAL_PREFIXES = ("eDP-", "LVDS-", "DSI-")
# Sizes some panels report as their aspect ratio instead of physical mm
# (mirrors sway/config/output.c and omarchy's shell/startup-cover.qml).
_ASPECT_RATIO_SIZES = frozenset({
    (1600, 900),
    (1600, 1000),
    (160, 90),
    (160, 100),
    (16, 9),
    (16, 10),
})
_MODE_RE = re.compile(r"^([1-9][0-9]*)x([1-9][0-9]*)$")


def parse_edid_physical_mm(edid: bytes) -> tuple[int, int] | None:
    """Return (width_mm, height_mm) from a base EDID block, or None.

    Matches Linux DRM (drm_edid.c): uses bytes 21 and 22 (cm * 10) when both
    are non-zero, falling back to the first Detailed Timing Descriptor's
    millimetre fields when the header encodes aspect ratio instead.
    """
    if len(edid) < 128 or edid[:8] != _EDID_HEADER:
        return None
    width_cm, height_cm = edid[21], edid[22]
    if width_cm > 0 and height_cm > 0:
        return width_cm * 10, height_cm * 10
    for offset in (54, 72, 90, 108):
        dtd = edid[offset:offset + 18]
        if (dtd[0] | (dtd[1] << 8)) == 0:
            continue
        h_mm = dtd[12] | ((dtd[14] & 0xF0) << 4)
        v_mm = dtd[13] | ((dtd[14] & 0x0F) << 8)
        if h_mm > 0 and v_mm > 0:
            return h_mm, v_mm
    return None


def parse_edid_preferred_mode(edid: bytes) -> tuple[int, int] | None:
    """Return (width, height) from EDID's first Detailed Timing Descriptor."""
    if len(edid) < 128 or edid[:8] != _EDID_HEADER:
        return None
    dtd = edid[54:72]
    if (dtd[0] | (dtd[1] << 8)) == 0:
        return None
    h_active = dtd[2] | ((dtd[4] & 0xF0) << 4)
    v_active = dtd[5] | ((dtd[7] & 0xF0) << 4)
    if h_active > 0 and v_active > 0:
        return h_active, v_active
    return None


def compute_splash_scale(width: int, height: int, mm_width: int, mm_height: int) -> int:
    """Mirror sway's compute_default_scale (sway/config/output.c):
    2 for a mode at least 1200 px tall at over 192 DPI both ways, else 1."""
    if (
        height < 1200
        or mm_width <= 0
        or mm_height <= 0
        or (mm_width, mm_height) in _ASPECT_RATIO_SIZES
    ):
        return 1
    dpi_x = width / (mm_width / 25.4)
    dpi_y = height / (mm_height / 25.4)
    return 2 if dpi_x > 192.0 and dpi_y > 192.0 else 1


def _card_driver_name(drm_root: Path, card_name: str) -> str:
    try:
        return os.path.basename(os.readlink(drm_root / card_name / "device" / "driver"))
    except OSError:
        return ""


def _connector_preferred_mode(connector: Path, edid: bytes) -> tuple[int, int] | None:
    try:
        modes_text = (connector / "modes").read_text(encoding="utf-8", errors="ignore")
    except OSError:
        modes_text = ""
    for line in modes_text.splitlines():
        match = _MODE_RE.match(line.strip())
        if match:
            return int(match.group(1)), int(match.group(2))
    return parse_edid_preferred_mode(edid)


def _connector_sort_key(connector_name: str) -> tuple[int, str]:
    suffix = connector_name.split("-", 1)[1] if "-" in connector_name else connector_name
    is_internal = 0 if suffix.startswith(_INTERNAL_PREFIXES) else 1
    return (is_internal, connector_name)


def detect_display_scales(drm_root: Path = Path("/sys/class/drm")) -> list[tuple[str, int]]:
    """Return deduplicated (WxH, scale) entries for connected native DRM displays.

    Internal panels (eDP/LVDS/DSI) sort before external outputs so the built-in
    panel wins if an external display shares the same resolution.
    """
    if not drm_root.is_dir():
        return []
    try:
        entries = sorted(
            (p for p in drm_root.iterdir() if p.name.startswith("card") and "-" in p.name),
            key=lambda p: _connector_sort_key(p.name),
        )
    except OSError:
        return []

    seen_modes: set[str] = set()
    results: list[tuple[str, int]] = []
    for connector in entries:
        card_name = connector.name.split("-", 1)[0]
        driver = _card_driver_name(drm_root, card_name)
        if not driver or driver in _FIRMWARE_DRIVERS:
            continue
        try:
            status = (connector / "status").read_text(encoding="utf-8", errors="ignore").strip()
        except OSError:
            continue
        if status != "connected":
            continue
        try:
            edid = (connector / "edid").read_bytes()
        except OSError:
            continue
        phys = parse_edid_physical_mm(edid)
        if phys is None:
            continue
        mode = _connector_preferred_mode(connector, edid)
        if mode is None:
            continue
        mode_str = f"{mode[0]}x{mode[1]}"
        if mode_str in seen_modes:
            continue
        seen_modes.add(mode_str)
        scale = compute_splash_scale(mode[0], mode[1], phys[0], phys[1])
        results.append((mode_str, scale))
    return results


def write_splash_scale_credential(
    esp_root: Path,
    drm_root: Path = Path("/sys/class/drm"),
) -> Path | None:
    """Write <esp_root>/loader/credentials/omarchy-splash-scale.cred if any
    connected native DRM display has readable EDID. Returns the written path
    or None when nothing could be detected."""
    scales = detect_display_scales(drm_root)
    if not scales:
        return None
    dest = esp_root / CREDENTIAL_RELPATH
    dest.parent.mkdir(parents=True, exist_ok=True)
    content = "".join(f"{mode}={scale}\n" for mode, scale in scales)
    stage = dest.with_name(f".{dest.name}.staging")
    try:
        stage.write_text(content, encoding="utf-8")
        os.replace(stage, dest)
    finally:
        try:
            stage.unlink(missing_ok=True)
        except OSError:
            pass
    return dest
