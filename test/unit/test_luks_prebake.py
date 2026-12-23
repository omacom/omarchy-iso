"""Pre-baked 16 MiB inline LUKS2 header derivation and consumption."""
from __future__ import annotations

import fcntl
import importlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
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


def _root_fstat(real_fstat):
    def wrapped(fd):
        st = real_fstat(fd)
        return types.SimpleNamespace(st_uid=0, st_mode=st.st_mode, st_size=st.st_size)
    return wrapped


class LuksPrebakeTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.prebake_dir = self.tmp / "omarchy-luks-prebake"
        self.state = self.tmp / "result.json"
        self.vk_dir = self.tmp / "vk"
        self.vk_dir.mkdir(mode=0o700)
        self.real_fstat = os.fstat

        self.enterContext(mock.patch.object(luks, "PREBAKE_DIR", self.prebake_dir))
        self.enterContext(mock.patch.object(luks, "STATE", self.state))
        self.enterContext(mock.patch.object(luks, "VOLUME_KEY_DIR", self.vk_dir))
        self.enterContext(mock.patch.object(luks, "memory_total", return_value=8 * 1024 * 1024))
        self.enterContext(mock.patch.object(luks, "memory_available", return_value=4 * 1024 * 1024))
        self.enterContext(mock.patch.object(luks, "memory_free", return_value=4 * 1024 * 1024))
        self.enterContext(mock.patch.object(luks, "has_aes_acceleration", return_value=True))
        self.enterContext(mock.patch.object(luks.os, "cpu_count", return_value=4))
        self.enterContext(mock.patch.object(luks.os, "fstat", side_effect=_root_fstat(self.real_fstat)))
        self.enterContext(mock.patch.object(luks, "_calibration_pending", return_value=False))
        self.enterContext(mock.patch.object(luks, "_verify_units_activating", return_value=False))

    def _make_target(self, name: str = "target.img", size: int = 64 * 1024 * 1024) -> Path:
        target = self.tmp / name
        with target.open("wb") as stream:
            stream.truncate(size)
        return target

    def _prebake_real(self, passphrase: bytes = b"hunter2-prebake", *, adiantum: bool = False) -> bool:
        if not shutil.which("cryptsetup"):
            self.skipTest("cryptsetup not installed")
        with mock.patch.object(luks, "cached_options", return_value=FAST_CALIBRATION), \
                mock.patch.object(luks, "has_aes_acceleration", return_value=not adiantum):
            return luks.prebake_luks_header(passphrase)

    def test_prebake_creates_private_16mib_header_without_storing_passphrase(self):
        passphrase = b"top-secret-wizard-passphrase"
        ok = self._prebake_real(passphrase)
        self.assertTrue(ok)
        self.assertEqual(stat.S_IMODE(self.prebake_dir.stat().st_mode), 0o700)

        header = self.prebake_dir / "header.bin"
        vkey = self.prebake_dir / "volume-key"
        meta_path = self.prebake_dir / "meta.json"
        for p in (header, vkey, meta_path):
            self.assertTrue(p.is_file(), f"missing {p.name}")
            self.assertEqual(stat.S_IMODE(p.stat().st_mode) & 0o077, 0)
            self.assertNotIn(passphrase, p.read_bytes())

        self.assertEqual(header.stat().st_size, luks.PREBAKE_HEADER_SIZE)
        self.assertEqual(vkey.stat().st_size, 64)
        meta = json.loads(meta_path.read_text())
        self.assertEqual(meta["schema"], 1)
        self.assertEqual(meta["header_size"], luks.PREBAKE_HEADER_SIZE)
        self.assertEqual(meta["sector_size"], 4096)
        self.assertEqual(meta["cipher"], "aes-xts-plain64")
        self.assertEqual(meta["key_size"], 512)
        self.assertEqual(meta["hash"], "sha512")

    def test_prebake_skips_on_empty_passphrase_low_ram_or_active_verify_when_uncached(self):
        self.assertFalse(luks.prebake_luks_header(b""))
        self.assertFalse(self.prebake_dir.exists())

        with mock.patch.object(luks, "memory_total", return_value=3 * 1024 * 1024):
            self.assertFalse(luks.prebake_luks_header(b"pw"))
        self.assertFalse(self.prebake_dir.exists())

        with mock.patch.object(luks, "cached_options", return_value=[]), \
                mock.patch.object(luks, "_verify_units_activating", return_value=True):
            self.assertFalse(luks.prebake_luks_header(b"pw"))
        self.assertFalse(self.prebake_dir.exists())

    def test_free_space_format_consumes_prebaked_header_on_larger_target_and_cleans_up(self):
        passphrase = b"free-space-secret"
        self.assertTrue(self._prebake_real(passphrase))
        target = self._make_target("freespace.img", 64 * 1024 * 1024)
        expected_vk = (self.prebake_dir / "volume-key").read_bytes()

        opened = []

        def fake_run(cmd, **kwargs):
            if cmd[:2] == ["cryptsetup", "open"]:
                vk_path = Path(cmd[cmd.index("--volume-key-file") + 1])
                opened.append((list(cmd), vk_path.read_bytes()))
                return subprocess.CompletedProcess(cmd, 0)
            raise AssertionError(f"unexpected cryptsetup call when prebaked header matches: {cmd}")

        with mock.patch.object(luks, "stop_calibration"), \
                mock.patch.object(luks.subprocess, "run", side_effect=fake_run):
            entry = luks.format_and_open_luks(str(target), "omarchy_root", passphrase)

        self.assertIsNone(entry)
        self.assertEqual(len(opened), 1)
        self.assertEqual(opened[0][1], expected_vk)
        self.assertFalse(self.prebake_dir.exists())
        self.assertEqual(list(self.vk_dir.iterdir()), [])

        dump = json.loads(subprocess.check_output(
            ["cryptsetup", "luksDump", "--dump-json-metadata", str(target)]
        ))
        self.assertEqual(list(dump["keyslots"]), ["0"])
        self.assertEqual(dump["segments"]["0"]["offset"], str(luks.PREBAKE_HEADER_SIZE))
        self.assertEqual(dump["segments"]["0"]["size"], "dynamic")
        self.assertEqual(dump["segments"]["0"]["sector_size"], 4096)
        self.assertEqual(dump["keyslots"]["0"]["kdf"]["type"], "argon2id")

        subprocess.run(
            ["cryptsetup", "open", "--test-passphrase", str(target)],
            input=passphrase, check=True, capture_output=True,
        )

    def test_full_disk_luks_tuning_consumes_prebaked_header_and_skips_deferred(self):
        passphrase = b"full-disk-secret"
        self.assertTrue(self._prebake_real(passphrase))
        target = self._make_target("fulldisk.img", 64 * 1024 * 1024)
        expected_vk = (self.prebake_dir / "volume-key").read_bytes()

        from archinstall_fakes import orchestrator_module

        calls = []

        def runner(cmd, input_data=None):
            calls.append((list(cmd), input_data))
            return types.SimpleNamespace(stdout=b"")

        class Luks2:
            def lock(self):
                pass

            def encrypt(self, key_file=None):
                from archinstall.lib.disk import luks as real
                res = real.run(ARCHINSTALL_CMD[:-1] + [str(target)], input_data=passphrase)
                _ = res.stdout.decode().rstrip()
                return key_file

        names = {
            "archinstall.lib.disk.luks": {"Luks2": Luks2, "run": runner},
            "archinstall.lib.command": {"run": runner},
            "archinstall.lib.exceptions": {"DiskError": RuntimeError},
            "archinstall.lib.log": {"debug": lambda *_: None},
        }
        with orchestrator_module("luks_tuning", names) as tuning:
            shared = importlib.import_module("orchestrator.luks_calibration")
            with mock.patch.object(shared, "PREBAKE_DIR", self.prebake_dir), \
                    mock.patch.object(shared, "VOLUME_KEY_DIR", self.vk_dir), \
                    mock.patch.object(shared, "STATE", self.state), \
                    mock.patch.object(shared, "has_aes_acceleration", return_value=True), \
                    mock.patch.object(shared, "stop_calibration"), \
                    mock.patch.object(shared.os, "fstat", side_effect=_root_fstat(self.real_fstat)):
                wrapped = tuning._with_calibration(Luks2.encrypt)
                handler = Luks2()
                handler.luks_dev_path = target
                handler.mapper_name = "root"
                handler.is_unlocked = lambda: len(calls) >= 1
                with tuning.defer_argon2_keyslot() as deferred:
                    wrapped(handler)
                    self.assertEqual(deferred, [])
                    self.assertEqual(calls, [])
                    self.assertFalse(getattr(handler, "omarchy_keep_volume_key", False))
                    self.assertEqual(handler.omarchy_volume_key.read_bytes(), expected_vk)
                    tuning._unlock(handler)
                self.assertFalse(self.prebake_dir.exists())
                self.assertEqual(list(self.vk_dir.iterdir()), [])
                self.assertEqual(calls[0][0][:2], ["cryptsetup", "open"])

        subprocess.run(
            ["cryptsetup", "open", "--test-passphrase", str(target)],
            input=passphrase, check=True, capture_output=True,
        )

    def test_prebake_consumed_once_second_partition_falls_back(self):
        passphrase = b"two-parts"
        self.assertTrue(self._prebake_real(passphrase))
        t1 = self._make_target("p1.img", 64 * 1024 * 1024)
        t2 = self._make_target("p2.img", 64 * 1024 * 1024)
        vk1 = luks.new_volume_key()
        vk2 = luks.new_volume_key()
        self.addCleanup(lambda: vk1.unlink(missing_ok=True))
        self.addCleanup(lambda: vk2.unlink(missing_ok=True))
        sync_calls = []
        with mock.patch.object(luks, "stop_calibration"), \
                mock.patch.object(luks, "can_defer_keyslot", return_value=False), \
                mock.patch.object(luks, "pretouch_for_format"):
            _, d1 = luks.run_luks_format(
                ARCHINSTALL_CMD[:-1] + [str(t1)],
                volume_key=vk1, passphrase=passphrase,
                run_deferred=lambda c: c, run_sync=lambda c: sync_calls.append(c),
            )
            _, d2 = luks.run_luks_format(
                ARCHINSTALL_CMD[:-1] + [str(t2)],
                volume_key=vk2, passphrase=passphrase,
                run_deferred=lambda c: c, run_sync=lambda c: sync_calls.append(c),
            )
        self.assertIsNone(d1)
        self.assertIsNone(d2)
        self.assertEqual(len(sync_calls), 1)
        self.assertIn(str(t2), sync_calls[0])

    def test_passphrase_mismatch_rejects_prebake_and_cleans_up(self):
        self.assertTrue(self._prebake_real(b"old-pass"))
        target = self._make_target("mismatch.img", 64 * 1024 * 1024)
        vk = luks.new_volume_key()
        self.addCleanup(lambda: vk.unlink(missing_ok=True))
        sync_calls = []
        with mock.patch.object(luks, "stop_calibration"), \
                mock.patch.object(luks, "can_defer_keyslot", return_value=False), \
                mock.patch.object(luks, "pretouch_for_format"):
            luks.run_luks_format(
                ARCHINSTALL_CMD[:-1] + [str(target)],
                volume_key=vk, passphrase=b"new-pass",
                run_deferred=lambda c: c, run_sync=lambda c: sync_calls.append(c),
            )
        self.assertEqual(len(sync_calls), 1)
        self.assertFalse(self.prebake_dir.exists())

    def test_custom_policy_staged_keyslot_and_non_4k_device_bypass_prebake(self):
        passphrase = b"policy-secret"
        cases = [
            ("custom_iter_time", [a if a != "2000" else "10000" for a in ARCHINSTALL_CMD[:-1]], 64 * 1024 * 1024, False),
            ("custom_hash", [a if a != "sha512" else "sha256" for a in ARCHINSTALL_CMD[:-1]], 64 * 1024 * 1024, False),
            ("custom_cipher", ARCHINSTALL_CMD[:-1] + ["--cipher", "serpent-xts-plain64"], 64 * 1024 * 1024, False),
            ("staged_keyslot", ARCHINSTALL_CMD[:-1], 64 * 1024 * 1024, True),
            ("non_4k_device", ARCHINSTALL_CMD[:-1], 64 * 1024 * 1024 + 512, False),
            ("tiny_device", ARCHINSTALL_CMD[:-1], 16 * 1024 * 1024, False),
        ]
        for label, cmd_prefix, size, staged in cases:
            with self.subTest(case=label):
                self.assertTrue(self._prebake_real(passphrase))
                target = self._make_target(f"{label}.img", size)
                vk = luks.new_volume_key()
                sync_calls = []
                try:
                    with mock.patch.object(luks, "stop_calibration"), \
                            mock.patch.object(luks, "can_defer_keyslot", return_value=False), \
                            mock.patch.object(luks, "pretouch_for_format"):
                        luks.run_luks_format(
                            cmd_prefix + [str(target)],
                            volume_key=vk, passphrase=passphrase,
                            run_deferred=lambda c: c,
                            run_sync=lambda c: sync_calls.append(c),
                            staged_keyslot=staged,
                        )
                finally:
                    vk.unlink(missing_ok=True)
                self.assertEqual(len(sync_calls), 1, f"{label} should bypass prebake")
                self.assertFalse(self.prebake_dir.exists(), f"{label} should clean stale prebake")

    def test_loose_permissions_and_symlinks_are_rejected(self):
        passphrase = b"perm-secret"
        self.assertTrue(self._prebake_real(passphrase))
        self.prebake_dir.chmod(0o755)
        target = self._make_target("perm.img", 64 * 1024 * 1024)
        vk = luks.new_volume_key()
        self.addCleanup(lambda: vk.unlink(missing_ok=True))
        self.assertFalse(luks.apply_prebaked_header(str(target), passphrase, vk))

        # Symlinked PREBAKE_DIR must also be refused without touching link target.
        real_dir = self.tmp / "real"
        real_dir.mkdir(mode=0o700)
        marker = real_dir / "keep"
        marker.write_text("keep")
        self.prebake_dir.chmod(0o700)
        luks.cleanup_prebaked_header()
        self.prebake_dir.symlink_to(real_dir)
        self.assertFalse(luks.apply_prebaked_header(str(target), passphrase, vk))
        self.assertTrue(marker.exists())
        self.prebake_dir.unlink()

    def test_adiantum_prebake_without_aes_acceleration(self):
        if not shutil.which("cryptsetup"):
            self.skipTest("cryptsetup not installed")
        passphrase = b"adiantum-secret"
        try:
            ok = self._prebake_real(passphrase, adiantum=True)
        except subprocess.CalledProcessError:
            self.skipTest("kernel offers no Adiantum to cryptsetup")
        if not ok:
            self.skipTest("kernel offers no Adiantum to cryptsetup")
        target = self._make_target("adiantum.img", 64 * 1024 * 1024)
        with mock.patch.object(luks, "has_aes_acceleration", return_value=False):
            vk = luks.new_volume_key()
            self.addCleanup(lambda: vk.unlink(missing_ok=True))
            self.assertEqual(vk.stat().st_size, 32)
            self.assertTrue(luks.apply_prebaked_header(str(target), passphrase, vk))
        dump = json.loads(subprocess.check_output(
            ["cryptsetup", "luksDump", "--dump-json-metadata", str(target)]
        ))
        self.assertEqual(dump["segments"]["0"]["encryption"], luks.ADIANTUM_CIPHER)
        self.assertEqual(dump["keyslots"]["0"]["key_size"], 32)
        subprocess.run(
            ["cryptsetup", "open", "--test-passphrase", str(target)],
            input=passphrase, check=True, capture_output=True,
        )

    def test_cleanup_terminates_active_locked_prebake_and_removes_dir(self):
        self.prebake_dir.mkdir(mode=0o700)
        lock_path = self.prebake_dir / "lock"
        pid_path = self.prebake_dir / "pid"
        # Spawn a child holding flock on lock_path just like an in-flight prebake.
        child = subprocess.Popen(
            [
                sys.executable, "-c",
                "import fcntl, os, sys, time; "
                "fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600); "
                "fcntl.flock(fd, fcntl.LOCK_EX); "
                "open(sys.argv[2], \"w\").write(str(os.getpid())); "
                "print(\"ready\", flush=True); "
                "time.sleep(30)",
                str(lock_path), str(pid_path),
            ],
            stdout=subprocess.PIPE,
            text=True,
        )
        try:
            self.assertEqual(child.stdout.readline().strip(), "ready")
            luks.cleanup_prebaked_header()
            self.assertIsNotNone(child.wait(timeout=5))
            self.assertFalse(self.prebake_dir.exists())
        finally:
            if child.stdout is not None:
                child.stdout.close()
            if child.poll() is None:
                child.kill()
                child.wait()

    def test_disk_write_error_cleans_prebake_and_propagates(self):
        passphrase = b"io-err-secret"
        self.assertTrue(self._prebake_real(passphrase))
        target = self._make_target("ioerr.img", 64 * 1024 * 1024)
        vk = luks.new_volume_key()
        self.addCleanup(lambda: vk.unlink(missing_ok=True))
        with mock.patch.object(luks, "_write_prebaked_header", side_effect=OSError("EIO")), \
                self.assertRaises(OSError):
            luks.apply_prebaked_header(str(target), passphrase, vk)
        self.assertFalse(self.prebake_dir.exists())

    def test_apply_waits_on_flock_for_in_flight_prebake(self):
        if not shutil.which("cryptsetup"):
            self.skipTest("cryptsetup not installed")
        import threading

        passphrase = b"concurrent-secret"
        target = self._make_target("concurrent.img", 64 * 1024 * 1024)
        vk = luks.new_volume_key()
        self.addCleanup(lambda: vk.unlink(missing_ok=True))

        results = []

        def run_prebake():
            results.append(self._prebake_real(passphrase))

        worker = threading.Thread(target=run_prebake)
        worker.start()
        deadline = time.monotonic() + 5.0
        lock_path = self.prebake_dir / "lock"
        while time.monotonic() < deadline and not lock_path.exists():
            time.sleep(0.01)
        self.assertTrue(lock_path.exists(), "prebake did not create lock file")
        # Call apply_prebaked_header while prebake is in flight (blocks on flock).
        applied = luks.apply_prebaked_header(str(target), passphrase, vk)
        worker.join(timeout=15)
        self.assertEqual(results, [True])
        self.assertTrue(applied)
        self.assertFalse(self.prebake_dir.exists())
        subprocess.run(
            ["cryptsetup", "open", "--test-passphrase", str(target)],
            input=passphrase, check=True, capture_output=True,
        )

    def test_cli_prebake_and_cleanup_subcommands(self):
        if not shutil.which("cryptsetup"):
            self.skipTest("cryptsetup not installed")
        fake_stdin = types.SimpleNamespace(buffer=types.SimpleNamespace(read=lambda: b"cli-secret"))
        with mock.patch.object(luks.sys, "argv", ["omarchy-luks-calibrate", "prebake"]),                 mock.patch.object(luks.sys, "stdin", fake_stdin),                 mock.patch.object(luks, "cached_options", return_value=FAST_CALIBRATION):
            luks.main()
        self.assertTrue((self.prebake_dir / "meta.json").is_file())
        with mock.patch.object(luks.sys, "argv", ["omarchy-luks-calibrate", "prebake-cleanup"]):
            luks.main()
        self.assertFalse(self.prebake_dir.exists())

    def test_main_cleans_prebaked_header_when_from_env_fails(self):
        from orchestrator import main as orchestrator_main

        self.prebake_dir.mkdir(mode=0o700, exist_ok=True)
        (self.prebake_dir / "header.bin").write_bytes(b"stale-header")
        (self.prebake_dir / "volume-key").write_bytes(b"stale-key")
        with (
            mock.patch.object(orchestrator_main.luks_calibration, "PREBAKE_DIR", self.prebake_dir),
            mock.patch.object(
                orchestrator_main.InstallContext,
                "from_env",
                side_effect=RuntimeError("selected disk vanished"),
            ),
            mock.patch.object(orchestrator_main, "error"),
        ):
            rc = orchestrator_main.main()
        self.assertEqual(rc, 2)
        self.assertFalse(self.prebake_dir.exists())

    def test_main_cleans_prebaked_header_on_unexpected_from_env_error(self):
        from orchestrator import main as orchestrator_main

        self.prebake_dir.mkdir(mode=0o700, exist_ok=True)
        (self.prebake_dir / "volume-key").write_bytes(b"stale-key")
        with (
            mock.patch.object(orchestrator_main.luks_calibration, "PREBAKE_DIR", self.prebake_dir),
            mock.patch.object(
                orchestrator_main.InstallContext,
                "from_env",
                side_effect=OSError("boom"),
            ),
            self.assertRaises(OSError),
        ):
            orchestrator_main.main()
        self.assertFalse(self.prebake_dir.exists())

    def test_main_cleans_prebaked_header_on_phase_error(self):
        from archinstall_fakes import orchestrator_module

        self.prebake_dir.mkdir(mode=0o700, exist_ok=True)
        (self.prebake_dir / "volume-key").write_bytes(b"stale-key")
        fake_ctx = types.SimpleNamespace(username="test", target="/mnt", state={})
        with orchestrator_module("phases_impl") as phases_impl:
            orchestrator_main = importlib.import_module("orchestrator.main")
            shared_luks = importlib.import_module("orchestrator.luks_calibration")
            with (
                mock.patch.object(shared_luks, "PREBAKE_DIR", self.prebake_dir),
                mock.patch.object(orchestrator_main.InstallContext, "from_env", return_value=fake_ctx),
                mock.patch.object(orchestrator_main, "build_phases", return_value=[]),
                mock.patch.object(orchestrator_main, "run", side_effect=orchestrator_main.PhaseError("fail")),
                mock.patch.object(orchestrator_main, "info"),
                mock.patch.object(orchestrator_main, "error"),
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
                rc = orchestrator_main.main()
        self.assertEqual(rc, 1)
        self.assertFalse(self.prebake_dir.exists())

    def test_configurator_wires_prebake_start_stop_and_exit_trap(self):
        src = (ROOT / "configs/airootfs/root/configurator").read_text()
        self.assertIn("start_luks_prebake", src)
        self.assertIn("stop_luks_prebake", src)
        self.assertIn("luks_prebake_keep", src)
        self.assertIn("orchestrator.luks_calibration prebake", src)
        self.assertIn("orchestrator.luks_calibration prebake-cleanup", src)


if __name__ == "__main__":
    unittest.main()
