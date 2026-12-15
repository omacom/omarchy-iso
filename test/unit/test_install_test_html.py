"""Unit tests for the self-contained HTML pull request artifact renderer."""

from __future__ import annotations

import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "test" / "install-test-comment"
WORKFLOW = ROOT / ".github" / "workflows" / "install-test-comment.yml"
sys.path.insert(0, str(ROOT / "test"))
import install_test_html  # noqa: E402


def make_png(width: int, height: int, rgb: tuple[int, int, int]) -> bytes:
    """Build a valid minimal RGB PNG with stdlib zlib."""
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    raw_row = b"\x00" + bytes(rgb) * width
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(raw_row * height))
        + chunk(b"IEND", b"")
    )


def make_large_noisy_png(width: int = 256, height: int = 256) -> bytes:
    """Build a valid PNG >32 KiB to exercise WebP compression."""
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    rows = bytearray()
    for y in range(height):
        rows.append(0)
        for x in range(width):
            rows.extend(((x * 7 + y * 13) & 0xFF, (x * 17 ^ y * 29) & 0xFF, (x + y * 5) & 0xFF))
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(rows), level=1))
        + chunk(b"IEND", b"")
    )


def populate_arch(
    root: Path,
    arch: str,
    run_id: int,
    *,
    build_s: str,
    install_s: float,
    phase1_s: float,
    phase2_s: float,
    fb_s: str,
    eb_s: str,
    rgb: tuple[int, int, int],
    phase1_name: str = "Installing Arch + Omarchy",
    checks_text: str | None = None,
    failed_units: str = "",
    failure_shot: bool = False,
) -> Path:
    folder = root / f"install-test-{run_id}-1-{arch}"
    if arch == "x86_64":
        base = folder / "omarchy-2026.12.15-x86_64-integration-luks"
        boot_dir = base / "runs" / "20261215-120000-boot"
        desk_dir = base / "runs" / "20261215-120100-desktop"
        inst_dir = base / "runs" / "20261215-115900-install"
        for d in (boot_dir, desk_dir, inst_dir):
            d.mkdir(parents=True, exist_ok=True)
        (inst_dir / "success-install-first-boot.png").write_bytes(make_png(16, 10, rgb))
        (boot_dir / "success-boot.png").write_bytes(make_png(16, 10, rgb))
        (desk_dir / "success-desktop-01-session.png").write_bytes(make_png(16, 10, rgb))
        (desk_dir / "desktop-timing.json").write_text(
            json.dumps({"login_to_hyprland_s": 0.4, "login_to_desktop_s": 1.2, "login_to_settled_s": 1.5}),
            encoding="utf-8",
        )
        (boot_dir / "failed-units.txt").write_text(failed_units, encoding="utf-8")
        (boot_dir / "systemd-analyze-blame.txt").write_text("214ms dev-mapper-root.device\n", encoding="utf-8")
        (inst_dir / "install-serial.log").write_text("x86 serial boot log\n", encoding="utf-8")
        if failure_shot:
            (inst_dir / "failure-install-stopped.png").write_bytes(make_png(16, 10, (200, 10, 10)))
    else:
        base = folder / "aarch64-integration"
        boot_dir = base / "runs" / "everyday-boot"
        shots_dir = base / "shots"
        boot_dir.mkdir(parents=True, exist_ok=True)
        shots_dir.mkdir(parents=True, exist_ok=True)
        (shots_dir / "installed.png").write_bytes(make_png(16, 10, rgb))
        (shots_dir / "everyday-boot.png").write_bytes(make_png(16, 10, rgb))
        if checks_text is not None:
            (base / "checks").write_text(checks_text, encoding="utf-8")
        if failure_shot:
            (shots_dir / "timeout.png").write_bytes(make_png(16, 10, (200, 10, 10)))

    (folder / "status").write_text("failure\n" if failure_shot else "success\n", encoding="utf-8")
    (folder / "build-seconds").write_text(build_s + "\n", encoding="utf-8")
    (folder / "iso-bytes").write_text("6442450944\n", encoding="utf-8")
    (base / "omarchy-install-timing.json").write_text(
        json.dumps({
            "duration": install_s,
            "live_boot_seconds": 3.5,
            "phases": [
                {
                    "name": phase1_name,
                    "elapsed": phase1_s,
                    "steps": [{"name": "Write root image", "elapsed": round(phase1_s / 2, 2)}],
                },
                {"name": "Finalizing boot and user", "elapsed": phase2_s},
            ],
        }),
        encoding="utf-8",
    )
    (base / "first-boot-systemd-analyze.txt").write_text(
        f"Startup finished in 1.0s (firmware) + 1.0s (loader) + 1.0s (kernel) + {fb_s}s (userspace) = 5.0s\n",
        encoding="utf-8",
    )
    (boot_dir / "systemd-analyze.txt").write_text(
        f"Startup finished in 1.0s (firmware) + 1.0s (loader) + 1.0s (kernel) + {eb_s}s (userspace) = 5.0s\n",
        encoding="utf-8",
    )
    return folder


class InstallTestHtmlArtifactTests(unittest.TestCase):
    def test_html_renders_metrics_phases_screenshots_and_preserves_stdout(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            pr, base = work / "pr", work / "base"
            populate_arch(base, "x86_64", 1, build_s="70.0", install_s=14.0, phase1_s=4.0, phase2_s=1.0, fb_s="2.0", eb_s="1.8", rgb=(20, 40, 80))
            populate_arch(pr, "x86_64", 2, build_s="82.0", install_s=20.0, phase1_s=4.5, phase2_s=7.2, fb_s="2.1", eb_s="1.1", rgb=(40, 120, 80))
            populate_arch(
                base, "aarch64", 1, build_s="170.0", install_s=28.0, phase1_s=5.0, phase2_s=12.0, fb_s="3.0", eb_s="2.5", rgb=(30, 30, 30),
                checks_text="ok - no unit failed\nok - Hyprland is running\n",
            )
            populate_arch(
                pr, "aarch64", 2, build_s="160.0", install_s=26.0, phase1_s=4.2, phase2_s=11.8, fb_s="3.5", eb_s="2.5", rgb=(30, 30, 30),
                checks_text="ok - no unit failed\nok - Hyprland is running\n",
            )

            plain = subprocess.run(
                [str(SCRIPT), str(pr), str(base), "success", "https://github.com/omacom/omarchy-iso/actions/runs/2", "abcdef1234567890"],
                check=True, capture_output=True, text=True,
            )
            html_out = work / "report.html"
            with_html = subprocess.run(
                [str(SCRIPT), "--html", str(html_out), str(pr), str(base), "success", "https://github.com/omacom/omarchy-iso/actions/runs/2", "abcdef1234567890"],
                check=True, capture_output=True, text=True,
            )

            self.assertEqual(plain.stdout, with_html.stdout)
            doc = html_out.read_text(encoding="utf-8")
            self.assertTrue(doc.startswith("<!doctype html>"))
            self.assertIn("Install test", doc)
            self.assertIn("82.0 s", doc)
            self.assertIn("+12.0 s", doc)
            self.assertIn("Finalizing boot and user", doc)
            self.assertIn("dev-mapper-root.device", doc)
            self.assertIn("no unit failed", doc)
            self.assertIn("data:image/", doc)
            self.assertIn("compare-range", doc)
            self.assertIn("Identical to quattro", doc)

    def test_failure_screenshots_logs_escaping_and_symlink_protection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            pr, base = work / "pr", work / "base"
            base.mkdir()
            folder = populate_arch(
                pr, "x86_64", 9, build_s="70.0", install_s=15.0, phase1_s=4.0, phase2_s=2.0, fb_s="2.0", eb_s="2.0",
                rgb=(10, 20, 30),
                phase1_name="Phase <script>alert(1)</script>",
                failed_units="evil-<img src=x onerror=alert(1)>.service\n",
                failure_shot=True,
            )
            populate_arch(
                pr, "aarch64", 9, build_s="160.0", install_s=26.0, phase1_s=4.2, phase2_s=11.8, fb_s="3.5", eb_s="2.5",
                rgb=(30, 30, 30), failure_shot=True,
            )
            # >256 KiB install-serial.log with actual error at EOF.
            runs_dir = next(folder.rglob("20261215-115900-install"))
            (runs_dir / "install-serial.log").write_text(("noise line\n" * 30000) + "REAL_EOF_FAILURE_MARKER\n", encoding="utf-8")

            # Plant escaping symlink sorting AFTER a legitimate file to prove it never shadows it.
            secret = work / "outside.png"
            secret.write_bytes(make_png(8, 8, (255, 0, 255)))
            os.symlink(secret, runs_dir / "failure-symlink-escape.png")
            shadow_dir = folder / "zzz-shadow"
            shadow_dir.mkdir()
            os.symlink(secret, shadow_dir / "success-boot.png")
            (runs_dir / "failure-not-a-png.png").write_text("not really a png", encoding="utf-8")
            # IHDR bomb (>8192 px) must be rejected.
            bomb = b"\x89PNG\r\n\x1a\n" + struct.pack(">I4sIIBBBBB", 13, b"IHDR", 20000, 20000, 8, 2, 0, 0, 0) + b"\x00" * 16
            (runs_dir / "failure-ihdr-bomb.png").write_bytes(bomb)

            html_out = work / "fail.html"
            subprocess.run(
                [str(SCRIPT), "--html", str(html_out), str(pr), str(base), "failure", "javascript:alert(1)", "deadbeef12345678"],
                check=True, capture_output=True, text=True,
            )
            doc = html_out.read_text(encoding="utf-8")
            self.assertIn("failure-install-stopped", doc)
            self.assertIn("timeout", doc)  # aarch64 shots/timeout.png
            self.assertIn("REAL_EOF_FAILURE_MARKER", doc)
            self.assertIn("Everyday boot", doc)  # valid success-boot.png not shadowed by zzz-shadow symlink
            self.assertNotIn("failure-symlink-escape", doc)
            self.assertNotIn("failure-not-a-png", doc)
            self.assertNotIn("failure-ihdr-bomb", doc)
            self.assertNotIn("<script>alert(1)</script>", doc)
            self.assertNotIn("<img src=x", doc)
            self.assertNotIn("javascript:alert(1)", doc)
            self.assertLess(doc.index("Failure evidence"), doc.index("Screenshots"))

    def test_non_default_job_failure_names_failed_job_without_passing_log_tails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            pr, base = work / "pr", work / "base"
            base.mkdir()
            populate_arch(pr, "x86_64", 12, build_s="70.0", install_s=15.0, phase1_s=4.0, phase2_s=2.0, fb_s="2.0", eb_s="2.0", rgb=(10, 20, 30))
            (pr / "jobs.tsv").write_text(
                "# attempt=1\n"
                "x86_64: default\t1\tsuccess\t2026-12-15T12:00:00Z\n"
                "x86_64: default-hibernate\t1\tfailure\t2026-12-15T12:00:00Z\n",
                encoding="utf-8",
            )
            html_out = work / "nondef.html"
            subprocess.run(
                [str(SCRIPT), "--html", str(html_out), str(pr), str(base), "failure", "https://github.com/omacom/omarchy-iso/actions/runs/12", "abcdef1234567890"],
                check=True, capture_output=True, text=True,
            )
            doc = html_out.read_text(encoding="utf-8")
            self.assertIn("x86_64: default-hibernate", doc)
            self.assertNotIn("x86 serial boot log", doc)

    def test_large_png_compresses_to_webp_when_encoder_installed(self) -> None:
        raw = make_large_noisy_png()
        self.assertGreater(len(raw), 32_768)
        mime, encoded = install_test_html.compress_png(raw)
        if install_test_html.shutil.which("cwebp") or install_test_html.shutil.which("magick"):
            self.assertEqual(mime, "image/webp")
            self.assertLess(len(encoded), len(raw))
        else:
            self.assertEqual(mime, "image/png")

    def test_early_scenario_failure_selects_failing_scenario_log_not_later_passing_log(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            pr, base = work / "pr", work / "base"
            base.mkdir()
            folder = populate_arch(pr, "x86_64", 15, build_s="70.0", install_s=15.0, phase1_s=4.0, phase2_s=2.0, fb_s="2.0", eb_s="2.0", rgb=(10, 20, 30), failure_shot=False)
            (folder / "status").write_text("failure\n", encoding="utf-8")
            boot_dir = next(folder.rglob("20261215-120000-boot"))
            desk_dir = next(folder.rglob("20261215-120100-desktop"))
            (boot_dir / "failure-boot.png").write_bytes(make_png(16, 10, (200, 10, 10)))
            (boot_dir / "serial.log").write_text("EARLY_BOOT_FAILURE\n", encoding="utf-8")
            (desk_dir / "serial.log").write_text("LATER_DESKTOP_OK\n", encoding="utf-8")
            html_out = work / "early.html"
            subprocess.run(
                [str(SCRIPT), "--html", str(html_out), str(pr), str(base), "failure", "https://github.com/omacom/omarchy-iso/actions/runs/15", "abcdef1234567890"],
                check=True, capture_output=True, text=True,
            )
            doc = html_out.read_text(encoding="utf-8")
            self.assertIn("20261215-120000-boot/serial.log", doc)
            self.assertIn("EARLY_BOOT_FAILURE", doc)
            self.assertNotIn("LATER_DESKTOP_OK", doc)

    def test_workflow_publishes_embedded_html_without_extra_permissions(self) -> None:
        wf = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("--html", wf)
        self.assertIn("env -u GH_TOKEN", wf)
        self.assertIn("type=embedded_html", wf)
        self.assertIn("artifacts/install-test", wf)
        self.assertNotIn("contents: write", wf)


if __name__ == "__main__":
    unittest.main()
