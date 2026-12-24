"""Pre-baked 16 MiB inline LUKS2 header derivation, application, and cleanup."""
from __future__ import annotations

import importlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "configs/airootfs/usr/share/omarchy-iso"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from orchestrator import luks_calibration as luks  # noqa: E402

ARCHINSTALL_CMD = [
    "cryptsetup", "--batch-mode", "--verbose", "--type", "luks2",
    "--pbkdf", "argon2id", "--hash", "sha512", "--key-size", "512",
    "--iter-time", "2000", "--use-urandom", "luksFormat", "/dev/vda2",
]
FAST_CALIBRATION = [
    "--pbkdf-force-iterations", "4", "--pbkdf-memory", "65536", "--pbkdf-parallel", "2",
]


def _root_lstat(real_lstat):
    def wrapped(path, *args, **kwargs):
        st = real_lstat(path, *args, **kwargs)
        return os.stat_result((st.st_mode, st.st_ino, st.st_dev, st.st_nlink, 0, st.st_gid, st.st_size, st.st_atime, st.st_mtime, st.st_ctime))
    return wrapped


class LuksPrebakeTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.prebake_dir = self.tmp / "omarchy-luks-prebake"
        self.vk_dir = self.tmp / "vk"
        self.vk_dir.mkdir(mode=0o700)
        real_lstat = os.lstat

        self.enterContext(mock.patch.object(luks, "PREBAKE_DIR", self.prebake_dir))
        self.enterContext(mock.patch.object(luks, "VOLUME_KEY_DIR", self.vk_dir))
        self.enterContext(mock.patch.object(luks, "memory_total", return_value=8 * 1024 * 1024))
        self.enterContext(mock.patch.object(luks, "memory_available", return_value=4 * 1024 * 1024))
        self.enterContext(mock.patch.object(luks, "memory_free", return_value=4 * 1024 * 1024))
        self.enterContext(mock.patch.object(luks, "has_aes_acceleration", return_value=True))
        self.enterContext(mock.patch.object(luks, "cached_options", return_value=FAST_CALIBRATION))
        self.enterContext(mock.patch.object(luks.os, "lstat", side_effect=_root_lstat(real_lstat)))

    def _make_target(self, name: str = "target.img", size: int = 64 * 1024 * 1024) -> Path:
        target = self.tmp / name
        with target.open("wb") as f:
            f.truncate(size)
        return target

    def _luks_dump(self, path: Path) -> dict:
        out = subprocess.check_output(
            ["cryptsetup", "luksDump", "--dump-json-metadata", str(path)],
            stderr=subprocess.DEVNULL,
        )
        return json.loads(out)

    def test_prebake_and_apply_produces_valid_dynamic_slot0_luks2_and_cleans_up(self):
        if not shutil.which("cryptsetup"):
            self.skipTest("cryptsetup not installed")
        passphrase = b"correct-horse-battery-staple"
        self.assertTrue(luks.prebake_luks_header(passphrase, wait_for_calibration=False))
        self.assertEqual(stat.S_IMODE(os.stat(self.prebake_dir).st_mode), 0o700)
        self.assertEqual((self.prebake_dir / "header.bin").stat().st_size, luks.PREBAKE_HEADER_SIZE)
        self.assertNotIn(passphrase.decode(), (self.prebake_dir / "meta.json").read_text())

        target = self._make_target("disk.img", 96 * 1024 * 1024)
        cmd = [*ARCHINSTALL_CMD[:-1], str(target)]
        vk = luks.new_volume_key()
        self.addCleanup(lambda: vk.unlink(missing_ok=True))

        with mock.patch.object(luks, "stop_calibration"):
            result, deferred = luks.run_luks_format(
                cmd, passphrase=passphrase, volume_key=vk, allow_defer=True,
                run_sync=mock.Mock(side_effect=AssertionError("should not run cryptsetup luksFormat")),
                run_deferred=mock.Mock(side_effect=AssertionError("should not defer")),
            )
        self.assertEqual(result.returncode, 0)
        self.assertIsNone(deferred)
        self.assertFalse(self.prebake_dir.exists())

        meta = self._luks_dump(target)
        seg = meta["segments"]["0"]
        self.assertEqual(list(meta["keyslots"]), ["0"])
        self.assertEqual(seg["offset"], str(luks.PREBAKE_HEADER_SIZE))
        self.assertEqual(seg["size"], "dynamic")
        self.assertEqual(seg["sector_size"], luks.SECTOR_SIZE)
        self.assertEqual(seg["encryption"], "aes-xts-plain64")
        subprocess.run(
            ["cryptsetup", "open", "--test-passphrase", str(target)],
            input=passphrase, check=True, capture_output=True,
        )

    def test_adiantum_without_aes_acceleration(self):
        if not shutil.which("cryptsetup"):
            self.skipTest("cryptsetup not installed")
        passphrase = b"adiantum-pass"
        target = self._make_target("adiantum.img")
        vk = luks.new_volume_key()
        self.addCleanup(lambda: vk.unlink(missing_ok=True))
        with mock.patch.object(luks, "has_aes_acceleration", return_value=False):
            self.assertTrue(luks.prebake_luks_header(passphrase, wait_for_calibration=False))
            self.assertTrue(luks.apply_prebaked_header(str(target), passphrase, vk))
        self.assertEqual(self._luks_dump(target)["segments"]["0"]["encryption"], luks.ADIANTUM_CIPHER)
        self.assertEqual(len(vk.read_bytes()), luks.ADIANTUM_KEY_SIZE // 8)

    def test_passphrase_mismatch_or_custom_policy_falls_back_and_cleans_up(self):
        if not shutil.which("cryptsetup"):
            self.skipTest("cryptsetup not installed")
        target = self._make_target("fallback.img")
        vk = luks.new_volume_key()
        self.addCleanup(lambda: vk.unlink(missing_ok=True))

        self.assertTrue(luks.prebake_luks_header(b"first-pass", wait_for_calibration=False))
        self.assertFalse(luks.apply_prebaked_header(str(target), b"second-pass", vk))
        self.assertFalse(self.prebake_dir.exists())

        self.assertTrue(luks.prebake_luks_header(b"first-pass", wait_for_calibration=False))
        custom_cmd = [*ARCHINSTALL_CMD[:-1], "--cipher", "serpent-xts-plain64", str(target)]
        sync = mock.Mock(return_value=subprocess.CompletedProcess(custom_cmd, 0))
        with mock.patch.object(luks, "stop_calibration"):
            _, deferred = luks.run_luks_format(
                custom_cmd, passphrase=b"first-pass", volume_key=vk, allow_defer=False, run_sync=sync, run_deferred=mock.Mock(),
            )
        sync.assert_called_once()
        self.assertIsNone(deferred)
        self.assertFalse(self.prebake_dir.exists())

    def test_skips_prebake_on_low_ram_or_uncached_calibration(self):
        with mock.patch.object(luks, "memory_total", return_value=2 * 1024 * 1024):
            self.assertFalse(luks.prebake_luks_header(b"pw", wait_for_calibration=False))
        with mock.patch.object(luks, "memory_free", return_value=luks.FREE_HEADROOM - 1):
            self.assertFalse(luks.prebake_luks_header(b"pw", wait_for_calibration=False))
        with mock.patch.object(luks, "cached_options", return_value=[]):
            self.assertFalse(luks.prebake_luks_header(b"pw", wait_for_calibration=False))
        self.assertFalse(self.prebake_dir.exists())

    def test_apply_waits_on_flock_for_in_flight_prebake(self):
        if not shutil.which("cryptsetup"):
            self.skipTest("cryptsetup not installed")
        passphrase = b"concurrent-secret"
        target = self._make_target("concurrent.img")
        vk = luks.new_volume_key()
        self.addCleanup(lambda: vk.unlink(missing_ok=True))

        results: list[bool] = []
        worker = threading.Thread(
            target=lambda: results.append(luks.prebake_luks_header(passphrase, wait_for_calibration=False)),
        )
        worker.start()
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline and not (self.prebake_dir / "lock").exists():
            time.sleep(0.01)
        applied = luks.apply_prebaked_header(str(target), passphrase, vk)
        worker.join(timeout=15)
        self.assertEqual(results, [True])
        self.assertTrue(applied)
        self.assertFalse(self.prebake_dir.exists())

    def test_cleanup_stops_active_worker_and_removes_dir(self):
        self.prebake_dir.mkdir(mode=0o700)
        lock = self.prebake_dir / "lock"
        child = subprocess.Popen(
            [
                sys.executable, "-c",
                "import fcntl, os, signal, sys, time; "
                "signal.signal(signal.SIGTERM, lambda *_: sys.exit(0)); "
                f"fd = os.open({str(lock)!r}, os.O_CREAT | os.O_RDWR, 0o600); "
                "fcntl.flock(fd, fcntl.LOCK_EX); "
                "os.pwrite(fd, f'{os.getpid()}\\n'.encode(), 0); "
                "time.sleep(30)",
            ],
        )
        try:
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline and (not lock.exists() or not lock.read_text().strip()):
                time.sleep(0.01)
            luks.cleanup_prebaked_header()
            self.assertEqual(child.wait(timeout=5), 0)
            self.assertFalse(self.prebake_dir.exists())
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()

    def test_main_cleans_prebaked_header_on_early_and_phase_errors(self):
        from archinstall_fakes import orchestrator_module
        from orchestrator import main as orchestrator_main

        self.prebake_dir.mkdir(mode=0o700, exist_ok=True)
        (self.prebake_dir / "volume-key").write_bytes(b"stale")
        with (
            mock.patch.object(orchestrator_main.luks_calibration, "PREBAKE_DIR", self.prebake_dir),
            mock.patch.object(orchestrator_main.InstallContext, "from_env", side_effect=RuntimeError("disk vanished")),
            mock.patch.object(orchestrator_main, "error"),
        ):
            self.assertEqual(orchestrator_main.main(), 2)
        self.assertFalse(self.prebake_dir.exists())

        self.prebake_dir.mkdir(mode=0o700, exist_ok=True)
        (self.prebake_dir / "volume-key").write_bytes(b"stale")
        fake_ctx = types.SimpleNamespace(username="test", target="/mnt", state={})
        with orchestrator_module("phases_impl") as phases_impl:
            reloaded_main = importlib.import_module("orchestrator.main")
            reloaded_luks = importlib.import_module("orchestrator.luks_calibration")
            with (
                mock.patch.object(reloaded_luks, "PREBAKE_DIR", self.prebake_dir),
                mock.patch.object(reloaded_main.InstallContext, "from_env", return_value=fake_ctx),
                mock.patch.object(reloaded_main, "build_phases", return_value=[]),
                mock.patch.object(reloaded_main, "run", side_effect=reloaded_main.PhaseError("fail")),
                mock.patch.object(reloaded_main, "info"),
                mock.patch.object(reloaded_main, "error"),
                mock.patch.object(phases_impl, "boost_cpu_governor", return_value={}),
                mock.patch.object(phases_impl, "restore_cpu_governors"),
                mock.patch.object(phases_impl, "stop_target_keyring_init"),
                mock.patch.object(phases_impl, "stop_luks_keyslot_enroll"),
                mock.patch.object(phases_impl, "stop_efi_boot_register"),
                mock.patch.object(phases_impl, "stop_library_warmup"),
                mock.patch.object(phases_impl, "cleanup_bind_mounts"),
                mock.patch.object(phases_impl, "cleanup_target_hook_masks"),
                mock.patch.object(phases_impl, "cleanup_protected_state"),
            ):
                self.assertEqual(reloaded_main.main(), 1)
        self.assertFalse(self.prebake_dir.exists())

    def test_configurator_wires_prebake_and_exit_trap(self):
        src = (ROOT / "configs/airootfs/root/configurator").read_text()
        for token in ("start_luks_prebake", "stop_luks_prebake", "luks_prebake_keep",
                      "orchestrator.luks_calibration prebake", "orchestrator.luks_calibration prebake-cleanup"):
            self.assertIn(token, src)


if __name__ == "__main__":
    unittest.main()
