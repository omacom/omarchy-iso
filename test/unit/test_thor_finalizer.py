#!/usr/bin/python

"""The Thor system finalizer runs the port's apply-system helper and fails
early when a Thor target lacks it, or the PSEQ RTC blacklist it ships from
0.1.0-22, instead of falling back to the upstream one; the image's package is
checked before the disk is touched."""

import io
import subprocess
import sys
import tarfile
import tempfile
import time
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "configs/airootfs/usr/share/omarchy-iso"))
sys.modules.setdefault("orchestrator.archinstall_adapter", types.ModuleType("orchestrator.archinstall_adapter"))

from orchestrator import phases_impl  # noqa: E402

RTC_FILES = ("etc/modprobe.d/99-raytone-thor-rtc.conf", "etc/cmdline.d/99-raytone-thor-rtc.conf")
HELPER = "usr/bin/raytone-omarchy-apply-system"


class ThorFinalizerTest(unittest.TestCase):
    def make_target(self, helper, rtc=RTC_FILES):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        target = Path(tmp.name)
        if helper:
            path = target / "usr/bin/raytone-omarchy-apply-system"
            path.parent.mkdir(parents=True)
            path.write_text("#!/bin/sh\n")
        for name in rtc:
            path = target / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("module_blacklist=nvvrs-pseq-rtc,nvvrs_pseq_rtc\n")
        return target

    def run_finalizer(self, platform, helper, defer=False, rtc=RTC_FILES):
        ctx = types.SimpleNamespace(
            target=self.make_target(helper, rtc=rtc), username="raytone", defer_provisioning=defer
        )
        commands = []
        with mock.patch.object(phases_impl, "hw_platform", return_value=platform), \
             mock.patch.object(phases_impl, "_runtime_populates_target_keyring", return_value=False), \
             mock.patch.object(phases_impl, "_target_deferred_boot_hooks", return_value=()), \
             mock.patch.object(phases_impl, "_mask_mkinitcpio_pacman_hooks"), \
             mock.patch.object(phases_impl, "_unmask_mkinitcpio_pacman_hooks"), \
             mock.patch.object(phases_impl, "_run_target_setup_command", side_effect=lambda _ctx, cmd: commands.append(cmd)), \
             mock.patch.object(phases_impl, "_prune_xpadneo_for_other_kernels"):
            phases_impl.run_system_finalizer(ctx)
        return commands

    def test_thor_target_runs_the_port_helper(self):
        for defer in (False, True):
            with self.subTest(defer=defer):
                commands = self.run_finalizer("aarch64-thor", helper=True, defer=defer)
                self.assertEqual(len(commands), 1)
                self.assertEqual(commands[0][0], "/usr/bin/raytone-omarchy-apply-system")
                self.assertEqual("--defer-provisioning" in commands[0], defer)
                self.assertEqual("--install-user" in commands[0], not defer)

    def test_thor_target_without_the_helper_fails_before_anything_else(self):
        ctx = types.SimpleNamespace(target=self.make_target(False), username="raytone", defer_provisioning=False)
        with mock.patch.object(phases_impl, "hw_platform", return_value="aarch64-thor"), \
             mock.patch.object(phases_impl, "_runtime_populates_target_keyring") as keyring, \
             mock.patch.object(phases_impl, "_mask_mkinitcpio_pacman_hooks") as mask, \
             mock.patch.object(phases_impl, "_run_target_setup_command") as run, \
             self.assertRaisesRegex(RuntimeError, "raytone-omarchy-apply-system"):
            phases_impl.run_system_finalizer(ctx)
        run.assert_not_called()
        mask.assert_not_called()
        keyring.assert_not_called()

    def test_thor_target_older_than_0_1_0_22_fails_before_anything_else(self):
        # raytone-thor-omarchy 0.1.0-20 / -21 ships the helper but none of the
        # PSEQ RTC files; installing from it would reboot to a 1970 clock.
        for rtc in ((), RTC_FILES[:1], RTC_FILES[1:]):
            with self.subTest(rtc=rtc):
                ctx = types.SimpleNamespace(
                    target=self.make_target(True, rtc=rtc), username="raytone", defer_provisioning=False
                )
                with mock.patch.object(phases_impl, "hw_platform", return_value="aarch64-thor"), \
                     mock.patch.object(phases_impl, "_runtime_populates_target_keyring") as keyring, \
                     mock.patch.object(phases_impl, "_mask_mkinitcpio_pacman_hooks") as mask, \
                     mock.patch.object(phases_impl, "_run_target_setup_command") as run, \
                     self.assertRaisesRegex(RuntimeError, "0.1.0-22") as error:
                    phases_impl.run_system_finalizer(ctx)
                for name in set(RTC_FILES) - set(rtc):
                    self.assertIn(f"/{name}", str(error.exception))
                run.assert_not_called()
                mask.assert_not_called()
                keyring.assert_not_called()

    def test_other_platforms_do_not_need_the_rtc_files(self):
        commands = self.run_finalizer("aarch64-n1x", helper=False, defer=False, rtc=())
        self.assertEqual(commands[0][0], "/usr/bin/omarchy-apply-system")

    def test_other_platforms_run_the_upstream_helper(self):
        commands = self.run_finalizer("aarch64", helper=True)
        self.assertEqual(commands[0][0], "/usr/bin/omarchy-apply-system")


class ThorTargetPackagesPreflightTest(unittest.TestCase):
    """verify_thor_target_packages inspects the image's raytone-thor-omarchy
    package before the disk is touched, so a bundle older than 0.1.0-22 stops
    there instead of in the finalizer after the disk has been wiped."""

    def mirror(self):
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / "offline"
        path.mkdir()
        return path

    def write_package(self, mirror, members, symlinks=None, name="raytone-thor-omarchy-0.1.0-30-any.pkg.tar.gz"):
        with tarfile.open(mirror / name, "w:gz") as package:
            for member in members:
                data = b"x\n"
                info = tarfile.TarInfo(member)
                info.size = len(data)
                package.addfile(info, io.BytesIO(data))
            for link, target in (symlinks or {}).items():
                info = tarfile.TarInfo(link)
                info.type = tarfile.SYMTYPE
                info.linkname = target
                package.addfile(info)
        return mirror / name

    def detector(self, platform):
        scripts = Path(self.enterContext(tempfile.TemporaryDirectory()))
        path = scripts / "omarchy-hw-platform"
        path.write_text("#!/bin/bash\nprintf '%s\\n' '" + platform + "'\n")
        return path

    def check(self, platform, mirror, detector=None):
        detector = detector if detector is not None else self.detector(platform)
        with mock.patch.object(phases_impl, "THOR_PLATFORM_DETECTOR", detector):
            phases_impl.verify_thor_target_packages(mirror)

    def test_thor_with_a_complete_package_passes(self):
        mirror = self.mirror()
        self.write_package(mirror, ["usr/", HELPER, *RTC_FILES])
        self.check("aarch64-thor", mirror)

    def test_symlinked_members_must_resolve_to_a_packaged_file(self):
        mirror = self.mirror()
        self.write_package(
            mirror, [HELPER, RTC_FILES[0], "etc/cmdline.d/real.conf"],
            symlinks={RTC_FILES[1]: "real.conf"},
        )
        self.check("aarch64-thor", mirror)

        mirror = self.mirror()
        self.write_package(
            mirror, [HELPER, RTC_FILES[0]], symlinks={RTC_FILES[1]: "missing.conf"}
        )
        with self.assertRaisesRegex(RuntimeError, RTC_FILES[1]):
            self.check("aarch64-thor", mirror)

    def test_thor_package_older_than_0_1_0_22_fails_before_the_disk(self):
        for members in ((HELPER,), (HELPER, RTC_FILES[0]), (HELPER, RTC_FILES[1])):
            with self.subTest(members=members):
                mirror = self.mirror()
                self.write_package(mirror, list(members))
                with self.assertRaisesRegex(RuntimeError, "0.1.0-22") as error:
                    self.check("aarch64-thor", mirror)
                for name in set(RTC_FILES) - set(members):
                    self.assertIn(f"/{name}", str(error.exception))

    def test_thor_package_without_the_helper_fails_before_the_disk(self):
        mirror = self.mirror()
        self.write_package(mirror, list(RTC_FILES))
        with self.assertRaisesRegex(RuntimeError, HELPER):
            self.check("aarch64-thor", mirror)

    def test_thor_image_without_the_package_fails_before_the_disk(self):
        with self.assertRaisesRegex(RuntimeError, "no raytone-thor-omarchy package"):
            self.check("aarch64-thor", self.mirror())

    def test_other_platforms_are_not_checked(self):
        for platform in ("", "aarch64", "aarch64-n1x", "aarch64-gb10"):
            with self.subTest(platform=platform):
                self.check(platform, self.mirror())
        with self.subTest(detector="absent"):
            self.check("", self.mirror(), detector=Path("/nonexistent/omarchy-hw-platform"))

    def test_the_installer_does_not_touch_the_mirror_itself(self):
        # Detection, listing and reading all run in the worker; the parent
        # must not enumerate or open anything on the install medium.
        mirror = self.mirror()
        self.write_package(mirror, [HELPER, *RTC_FILES])
        detector = self.detector("aarch64-thor")
        error = AssertionError("the installer enumerated the mirror")
        with mock.patch.object(Path, "glob", side_effect=error), \
             mock.patch.object(Path, "iterdir", side_effect=error), \
             mock.patch.object(Path, "open", side_effect=error):
            self.check("aarch64-thor", mirror, detector=detector)

    def test_an_unreadable_package_is_reported(self):
        mirror = self.mirror()
        (mirror / "raytone-thor-omarchy-0.1.0-30-any.pkg.tar.xz").write_bytes(b"not a package")
        with self.assertRaisesRegex(RuntimeError, "could not read raytone-thor-omarchy"):
            self.check("aarch64-thor", mirror)

    def test_a_stalled_package_read_fails_at_the_deadline(self):
        # Listing the mirror and reading the package both run in the worker;
        # one stuck on a stalled medium is killed at the deadline, reaped,
        # and the installer fails instead of freezing.
        mirror = self.mirror()
        self.write_package(mirror, [HELPER, *RTC_FILES])
        scripts = Path(self.enterContext(tempfile.TemporaryDirectory()))
        reader = scripts / "stalled_reader.py"
        reader.write_text("import time\ntime.sleep(60)\n")
        real_popen = subprocess.Popen
        workers = []

        def recording_popen(*args, **kwargs):
            worker = real_popen(*args, **kwargs)
            workers.append(worker)
            return worker

        began = time.monotonic()
        with mock.patch.object(phases_impl, "THOR_PACKAGE_READER", reader), \
             mock.patch.object(phases_impl, "THOR_PACKAGE_READ_TIMEOUT", 0.3), \
             mock.patch.object(phases_impl.subprocess, "Popen", side_effect=recording_popen):
            with self.assertRaisesRegex(RuntimeError, "install medium stopped responding"):
                phases_impl.verify_thor_target_packages(mirror)
        self.assertLess(time.monotonic() - began, 5)
        self.assertEqual(len(workers), 1)
        self.assertIsNotNone(workers[0].returncode, "the killed reader was not reaped")

    def test_a_stalled_mirror_enumeration_fails_at_the_deadline(self):
        # The real worker with its directory listing blocked on the medium.
        mirror = self.mirror()
        self.write_package(mirror, [HELPER, *RTC_FILES])
        scripts = Path(self.enterContext(tempfile.TemporaryDirectory()))
        wrapper = scripts / "stalled_enumeration.py"
        wrapper.write_text(
            "import pathlib, runpy, time\n"
            "real_glob = pathlib.Path.glob\n"
            "def stalled_glob(self, pattern):\n"
            "    time.sleep(60)\n"
            "    return real_glob(self, pattern)\n"
            "pathlib.Path.glob = stalled_glob\n"
            f"runpy.run_path({str(phases_impl.THOR_PACKAGE_READER)!r}, run_name='__main__')\n"
        )
        began = time.monotonic()
        with mock.patch.object(phases_impl, "THOR_PACKAGE_READER", wrapper), \
             mock.patch.object(phases_impl, "THOR_PACKAGE_READ_TIMEOUT", 0.5), \
             mock.patch.object(phases_impl, "THOR_PLATFORM_DETECTOR", self.detector("aarch64-thor")):
            with self.assertRaisesRegex(RuntimeError, "install medium stopped responding"):
                phases_impl.verify_thor_target_packages(mirror)
        self.assertLess(time.monotonic() - began, 5)

    def test_a_stalled_platform_detection_fails_at_the_deadline(self):
        # The detector is on the install medium too; it runs in the worker.
        scripts = Path(self.enterContext(tempfile.TemporaryDirectory()))
        stalled_detector = scripts / "omarchy-hw-platform"
        stalled_detector.write_text("#!/bin/bash\nsleep 10\n")
        began = time.monotonic()
        with mock.patch.object(phases_impl, "THOR_PLATFORM_DETECTOR", stalled_detector), \
             mock.patch.object(phases_impl, "THOR_PACKAGE_READ_TIMEOUT", 0.5):
            with self.assertRaisesRegex(RuntimeError, "install medium stopped responding"):
                phases_impl.verify_thor_target_packages(self.mirror())
        self.assertLess(time.monotonic() - began, 5)

    def test_a_reader_that_never_starts_fails_at_the_deadline(self):
        # Popen waits for the child's exec; an interpreter page read stuck on
        # a dead medium must not hold preparing the install target. Once the
        # start returns after the installer gave up, the worker is stopped.
        import threading

        release = threading.Event()
        workers = []
        made = []
        real_thread = threading.Thread

        class RecordingThread(real_thread):
            def __init__(self, *args, **kwargs):
                super().__init__(*args, **kwargs)
                made.append(self)

        def slow_popen(*_args, **_kwargs):
            release.wait(10)
            worker = mock.Mock()
            worker.returncode = 0
            worker.communicate.return_value = ("", "")
            workers.append(worker)
            return worker

        began = time.monotonic()
        with mock.patch.object(phases_impl, "THOR_PACKAGE_READ_TIMEOUT", 0.3), \
             mock.patch.object(phases_impl, "THOR_PACKAGE_SPAWN_GRACE", 0.3), \
             mock.patch.object(phases_impl.subprocess, "Popen", side_effect=slow_popen), \
             mock.patch.object(threading, "Thread", RecordingThread):
            with self.assertRaisesRegex(RuntimeError, "install medium stopped responding"):
                phases_impl.verify_thor_target_packages(self.mirror())
            elapsed = time.monotonic() - began
            release.set()
            for thread in made:
                thread.join(timeout=2)
                self.assertFalse(thread.is_alive())
        self.assertLess(elapsed, 5)
        self.assertEqual(len(workers), 1)
        workers[0].kill.assert_called_once_with()

    def test_an_unkillable_reader_is_not_waited_on(self):
        # A read stuck in the kernel does not exit on SIGKILL: after the kill
        # and a bounded grace the installer closes the pipes and fails.
        worker = mock.Mock()
        worker.communicate.side_effect = [
            subprocess.TimeoutExpired("reader", phases_impl.THOR_PACKAGE_READ_TIMEOUT),
            subprocess.TimeoutExpired("reader", 2),
        ]
        closed = []
        worker.stdout = mock.Mock()
        worker.stdout.close.side_effect = lambda: closed.append("stdout")
        worker.stderr = mock.Mock()
        worker.stderr.close.side_effect = lambda: closed.append("stderr")
        with mock.patch.object(phases_impl.subprocess, "Popen", return_value=worker):
            with self.assertRaisesRegex(RuntimeError, "install medium stopped responding"):
                phases_impl.verify_thor_target_packages(self.mirror())
        self.assertEqual(
            worker.communicate.call_args_list,
            [mock.call(timeout=phases_impl.THOR_PACKAGE_READ_TIMEOUT), mock.call(timeout=2)],
        )
        worker.kill.assert_called_once_with()
        worker.wait.assert_not_called()
        self.assertEqual(closed, ["stdout", "stderr"])

    def test_reader_failures_are_reported(self):
        scripts = Path(self.enterContext(tempfile.TemporaryDirectory()))
        failing = scripts / "failing_reader.py"
        failing.write_text("import sys\nsys.stderr.write('boom\\n')\nsys.exit(3)\n")
        with mock.patch.object(phases_impl, "THOR_PACKAGE_READER", failing):
            with self.assertRaisesRegex(RuntimeError, r"failed \(3\).*boom"):
                phases_impl.verify_thor_target_packages(self.mirror())
        garbage = scripts / "garbage_reader.py"
        garbage.write_text("print('not json')\n")
        with mock.patch.object(phases_impl, "THOR_PACKAGE_READER", garbage):
            with self.assertRaisesRegex(RuntimeError, "no usable result"):
                phases_impl.verify_thor_target_packages(self.mirror())
        usage = scripts / "usage_reader.py"
        usage.write_text("import json, sys\njson.dump({'error': 'usage: test'}, sys.stdout)\n")
        with mock.patch.object(phases_impl, "THOR_PACKAGE_READER", usage):
            with self.assertRaisesRegex(RuntimeError, "could not inspect the install medium"):
                phases_impl.verify_thor_target_packages(self.mirror())
        no_platform = scripts / "no_platform_reader.py"
        no_platform.write_text("print('{}')\n")
        with mock.patch.object(phases_impl, "THOR_PACKAGE_READER", no_platform):
            with self.assertRaisesRegex(RuntimeError, "no usable result"):
                phases_impl.verify_thor_target_packages(self.mirror())

    def test_every_package_in_the_mirror_must_be_complete(self):
        # A mirror with two copies is a build error: neither order of
        # complete and incomplete lets the check pass.
        for complete_version, incomplete_version in (("29", "30"), ("30", "29")):
            with self.subTest(complete=complete_version, incomplete=incomplete_version):
                mirror = self.mirror()
                complete_name = f"raytone-thor-omarchy-0.1.0-{complete_version}-any.pkg.tar.gz"
                incomplete_name = f"raytone-thor-omarchy-0.1.0-{incomplete_version}-any.pkg.tar.gz"
                self.write_package(mirror, [HELPER, *RTC_FILES], name=complete_name)
                self.write_package(mirror, [HELPER, RTC_FILES[0]], name=incomplete_name)
                with self.assertRaisesRegex(RuntimeError, "0.1.0-22") as error:
                    self.check("aarch64-thor", mirror)
                message = str(error.exception)
                self.assertIn(incomplete_name, message)
                self.assertIn(f"/{RTC_FILES[1]}", message)

    def full_disk_ctx(self):
        return types.SimpleNamespace(
            is_protected=False,
            target=Path("/mnt"),
            omarchy_install={},
            user_configuration={"disk_config": {"disk_encryption": {"encryption_type": "luks", "partitions": ["root"]}}},
            user_credentials={"encryption_password": "pw"},
        )

    def test_prepare_install_target_reads_the_package_after_the_medium_check(self):
        # A stalled USB makes verify_install_medium's helper fail first; the
        # package is read once the medium has been verified and hashed.
        ctx = types.SimpleNamespace(
            is_protected=False,
            target=Path("/mnt"),
            omarchy_install={},
            user_configuration={"disk_config": {}},
            user_credentials={},
        )
        events = []
        with mock.patch.object(phases_impl, "verify_thor_target_packages", side_effect=lambda *a: events.append("preflight")), \
             mock.patch.object(phases_impl, "free_space_plan", return_value=object()), \
             mock.patch.object(phases_impl, "verify_install_medium", side_effect=lambda _ctx: events.append("medium")), \
             mock.patch.object(phases_impl, "validate_free_space_plan", side_effect=lambda _ctx: events.append("plan")):
            phases_impl.prepare_install_target(ctx)
        self.assertEqual(events, ["medium", "plan", "preflight"])

    def test_prepare_install_target_preflights_before_releasing_the_disk(self):
        events = []
        with mock.patch.object(phases_impl, "verify_thor_target_packages", side_effect=lambda *a: events.append("preflight")), \
             mock.patch.object(phases_impl, "free_space_plan", return_value=None), \
             mock.patch.object(phases_impl, "verify_root_image_layout"), \
             mock.patch.object(phases_impl, "verify_disk_encryption"), \
             mock.patch.object(phases_impl, "verify_install_medium", side_effect=lambda _ctx: events.append("medium")), \
             mock.patch.object(phases_impl, "_release_install_disk", side_effect=lambda _ctx: events.append("release")):
            phases_impl.prepare_install_target(self.full_disk_ctx())
        self.assertEqual(events, ["medium", "preflight", "release"])

    def test_a_failed_medium_check_skips_the_preflight(self):
        with mock.patch.object(phases_impl, "verify_thor_target_packages") as preflight, \
             mock.patch.object(phases_impl, "free_space_plan", return_value=None), \
             mock.patch.object(phases_impl, "verify_root_image_layout"), \
             mock.patch.object(phases_impl, "verify_disk_encryption"), \
             mock.patch.object(phases_impl, "verify_install_medium", side_effect=RuntimeError("install medium stopped responding")), \
             mock.patch.object(phases_impl, "_release_install_disk") as release, \
             self.assertRaisesRegex(RuntimeError, "stopped responding"):
            phases_impl.prepare_install_target(self.full_disk_ctx())
        preflight.assert_not_called()
        release.assert_not_called()

    def test_a_failed_preflight_does_not_release_the_disk(self):
        with mock.patch.object(phases_impl, "verify_thor_target_packages", side_effect=RuntimeError("no raytone-thor-omarchy package")), \
             mock.patch.object(phases_impl, "free_space_plan", return_value=None), \
             mock.patch.object(phases_impl, "verify_root_image_layout"), \
             mock.patch.object(phases_impl, "verify_disk_encryption"), \
             mock.patch.object(phases_impl, "verify_install_medium"), \
             mock.patch.object(phases_impl, "_release_install_disk") as release, \
             self.assertRaisesRegex(RuntimeError, "no raytone-thor-omarchy package"):
            phases_impl.prepare_install_target(self.full_disk_ctx())
        release.assert_not_called()

    def test_protected_install_checks_the_package_after_the_medium(self):
        ctx = types.SimpleNamespace(
            is_protected=True,
            target=Path("/mnt"),
            omarchy_install={"storage": {"luks_uuid": "dead-beef"}},
            user_configuration={"disk_config": {"config_type": "pre_mounted_config"}},
        )
        events = []
        with mock.patch.object(phases_impl, "free_space_plan", return_value=None), \
             mock.patch.object(phases_impl, "verify_protected_mounts", side_effect=lambda _ctx: events.append("mounts")), \
             mock.patch.object(phases_impl, "_root_image_target_mounts", return_value=([], "/dev/mapper/omarchy_root")), \
             mock.patch.object(phases_impl, "verify_pre_mounted_root_empty", side_effect=lambda *_args: events.append("empty")), \
             mock.patch.object(phases_impl, "verify_install_medium", side_effect=lambda _ctx: events.append("medium")), \
             mock.patch.object(phases_impl, "verify_thor_target_packages", side_effect=lambda *a: events.append("preflight")):
            phases_impl.prepare_install_target(ctx)
        self.assertEqual(events, ["mounts", "empty", "medium", "preflight"])


if __name__ == "__main__":
    unittest.main()
