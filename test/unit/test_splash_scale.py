#!/usr/bin/python

"""Unit tests for EDID-based boot splash scale credential generation."""

import os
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

from orchestrator import splash_scale  # noqa: E402


def _make_edid(
    width: int,
    height: int,
    *,
    width_cm: int = 0,
    height_cm: int = 0,
    dtd_mm_width: int = 0,
    dtd_mm_height: int = 0,
    include_dtd: bool = True,
) -> bytes:
    """Build a minimal 128-byte EDID 1.4 block."""
    buf = bytearray(128)
    buf[0:8] = b"\x00\xff\xff\xff\xff\xff\xff\x00"
    buf[21] = width_cm
    buf[22] = height_cm
    if include_dtd:
        # Non-zero pixel clock marks a Detailed Timing Descriptor.
        buf[54] = 0x10
        buf[55] = 0x20
        buf[54 + 2] = width & 0xFF
        buf[54 + 4] = ((width >> 8) & 0x0F) << 4
        buf[54 + 5] = height & 0xFF
        buf[54 + 7] = ((height >> 8) & 0x0F) << 4
        buf[54 + 12] = dtd_mm_width & 0xFF
        buf[54 + 13] = dtd_mm_height & 0xFF
        buf[54 + 14] = (((dtd_mm_width >> 8) & 0x0F) << 4) | ((dtd_mm_height >> 8) & 0x0F)
    return bytes(buf)


class TestEdidParsing(unittest.TestCase):
    def test_uses_header_cm_fields_like_linux_drm(self):
        # Framework 13 2.8K panel: 29 cm x 19 cm (DTD has 285 mm x 190 mm).
        edid = _make_edid(2880, 1920, width_cm=29, height_cm=19, dtd_mm_width=285, dtd_mm_height=190)
        self.assertEqual(splash_scale.parse_edid_physical_mm(edid), (290, 190))
        self.assertEqual(splash_scale.parse_edid_preferred_mode(edid), (2880, 1920))

    def test_falls_back_to_dtd_mm_when_header_encodes_aspect_ratio(self):
        # EDID 1.4 sets byte 22 to 0 when byte 21 encodes landscape aspect ratio.
        edid = _make_edid(2880, 1800, width_cm=61, height_cm=0, dtd_mm_width=301, dtd_mm_height=188)
        self.assertEqual(splash_scale.parse_edid_physical_mm(edid), (301, 188))

    def test_rejects_short_or_corrupt_edid(self):
        self.assertIsNone(splash_scale.parse_edid_physical_mm(b""))
        self.assertIsNone(splash_scale.parse_edid_physical_mm(b"\x00" * 128))
        self.assertIsNone(splash_scale.parse_edid_preferred_mode(b"\x00" * 128))


class TestComputeSplashScale(unittest.TestCase):
    def test_matches_sway_compute_default_scale(self):
        # Framework 13 2.8K: 252 x 257 DPI, >= 1200 tall -> 2.
        self.assertEqual(splash_scale.compute_splash_scale(2880, 1920, 290, 190), 2)
        # 14-inch 2560x1600: ~216 DPI -> 2.
        self.assertEqual(splash_scale.compute_splash_scale(2560, 1600, 300, 190), 2)
        # 16-inch 2560x1600 (Framework 16): ~189 DPI -> 1.
        self.assertEqual(splash_scale.compute_splash_scale(2560, 1600, 344, 215), 1)
        # 27-inch 4K monitor: ~163 DPI -> 1.
        self.assertEqual(splash_scale.compute_splash_scale(3840, 2160, 600, 340), 1)
        # 27-inch 5K Apple Studio Display: ~218 DPI -> 2.
        self.assertEqual(splash_scale.compute_splash_scale(5120, 2880, 600, 340), 2)
        # Height < 1200 always stays 1 even at >192 DPI (e.g. small 1080p panel).
        self.assertEqual(splash_scale.compute_splash_scale(1920, 1080, 220, 120), 1)
        # Bogus aspect-ratio physical sizes stay 1.
        self.assertEqual(splash_scale.compute_splash_scale(2880, 1800, 160, 100), 1)
        self.assertEqual(splash_scale.compute_splash_scale(3840, 2160, 16, 9), 1)


class TestDetectAndWriteCredential(unittest.TestCase):
    def _add_connector(
        self,
        root: Path,
        card: str,
        connector: str,
        driver: str,
        *,
        status: str = "connected",
        modes: str = "",
        edid: bytes = b"",
    ) -> None:
        drivers = root / "drivers" / driver
        drivers.mkdir(parents=True, exist_ok=True)
        card_dev = root / "drm" / card / "device"
        card_dev.mkdir(parents=True, exist_ok=True)
        drv_link = card_dev / "driver"
        if not drv_link.exists() and not drv_link.is_symlink():
            os.symlink(drivers, drv_link)
        conn = root / "drm" / f"{card}-{connector}"
        conn.mkdir(parents=True, exist_ok=True)
        (conn / "status").write_text(f"{status}\n", encoding="utf-8")
        if modes:
            (conn / "modes").write_text(modes, encoding="utf-8")
        if edid:
            (conn / "edid").write_bytes(edid)

    def test_skips_firmware_and_disconnected_and_prefers_internal_panel(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Firmware simpledrm card must be ignored.
            self._add_connector(
                root, "card0", "Unknown-1", "simple-framebuffer",
                modes="2880x1920\n",
                edid=_make_edid(2880, 1920, width_cm=29, height_cm=19),
            )
            # External DP monitor sharing 2560x1600 at desktop DPI (scale 1)
            # plus a 4K external display.
            self._add_connector(
                root, "card1", "DP-1", "amdgpu",
                modes="2560x1600\n",
                edid=_make_edid(2560, 1600, width_cm=64, height_cm=40),
            )
            self._add_connector(
                root, "card1", "DP-2", "amdgpu",
                modes="3840x2160\n",
                edid=_make_edid(3840, 2160, width_cm=60, height_cm=34),
            )
            # Disconnected panel must be ignored.
            self._add_connector(
                root, "card1", "HDMI-A-1", "amdgpu",
                status="disconnected",
                modes="5120x2880\n",
                edid=_make_edid(5120, 2880, width_cm=60, height_cm=34),
            )
            # Internal eDP panel at 2560x1600 HiDPI (scale 2) must win over DP-1.
            self._add_connector(
                root, "card1", "eDP-1", "amdgpu",
                modes="2560x1600\n1920x1200\n",
                edid=_make_edid(2560, 1600, width_cm=30, height_cm=19),
            )

            scales = splash_scale.detect_display_scales(root / "drm")
            self.assertEqual(scales, [("2560x1600", 2), ("3840x2160", 1)])

            esp = root / "esp"
            written = splash_scale.write_splash_scale_credential(esp, root / "drm")
            self.assertEqual(written, esp / "loader/credentials/omarchy-splash-scale.cred")
            assert written is not None
            self.assertEqual(written.read_text(encoding="utf-8"), "2560x1600=2\n3840x2160=1\n")
            self.assertFalse(written.with_name(f".{written.name}.staging").exists())

    def test_falls_back_to_edid_dtd_mode_when_modes_missing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._add_connector(
                root, "card1", "eDP-1", "i915",
                edid=_make_edid(2880, 1920, width_cm=29, height_cm=19),
            )
            self.assertEqual(splash_scale.detect_display_scales(root / "drm"), [("2880x1920", 2)])

    def test_writes_nothing_when_no_native_edid_present(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._add_connector(root, "card0", "Unknown-1", "simple-framebuffer", modes="2880x1920\n")
            esp = root / "esp"
            self.assertIsNone(splash_scale.write_splash_scale_credential(esp, root / "drm"))
            self.assertFalse((esp / "loader/credentials/omarchy-splash-scale.cred").exists())

    def test_stage_helper_handles_write_errors_nonfatally(self):
        from orchestrator import phases_impl
        with tempfile.TemporaryDirectory() as tmp:
            esp = Path(tmp) / "esp"
            esp.mkdir()
            with mock.patch(
                "orchestrator.splash_scale.write_splash_scale_credential",
                side_effect=OSError("read-only ESP"),
            ):
                # Must not raise and abort installation.
                phases_impl._stage_splash_scale_credential(esp)


if __name__ == "__main__":
    unittest.main()
