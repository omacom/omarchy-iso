"""Unit tests for how the orchestrator writes the root image to the target.

_mount_root_image mounts the ISO's omarchy-root.sfs for dd, with threads=multi,
and without it on a kernel that refuses the option; subprocess.run is stubbed.

_write_root_image_parallel runs omarchy-image-write write-squashfs and decides from
its exit status whether the image is on the target (0), whether dd should write
it instead because the tool refused it untouched (2), or whether the install has
failed (1). A stub stands in for the tool; image-write-test.sh tests the tool.

_write_root_image_dd is run for real, dd against temp files.
"""

import os
import signal
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "configs/airootfs/usr/share/omarchy-iso"))

sys.modules.setdefault(
    "orchestrator.archinstall_adapter", types.ModuleType("orchestrator.archinstall_adapter")
)

from orchestrator import phases_impl  # noqa: E402


class MountRootImageTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.tmp)], check=False))
        self.mnt = self.tmp / "root-image"
        for name, value in (("ROOT_IMAGE_MOUNT", self.mnt), ("info", lambda _message: None)):
            patcher = mock.patch.object(phases_impl, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.calls = []

    def mount(self, refuse_threads=False):
        def run(argv, **kwargs):
            self.calls.append(list(argv))
            if refuse_threads and "ro,loop,threads=multi" in argv:
                return subprocess.CompletedProcess(argv, 32, "", "bad option")
            (self.mnt / phases_impl.ROOT_IMAGE_FILE).write_bytes(b"\0" * 4096)
            return subprocess.CompletedProcess(argv, 0, "", "")

        with mock.patch.object(phases_impl.subprocess, "run", side_effect=run), \
             mock.patch.object(phases_impl.os.path, "ismount", return_value=False):
            return phases_impl._mount_root_image(Path("/medium/omarchy-root.sfs"))

    def test_mounts_multithreaded_and_returns_the_image_inside(self):
        image = self.mount()
        self.assertEqual(image, self.mnt / "omarchy-root.img")
        self.assertEqual(self.calls, [["mount", "-t", "squashfs", "-o", "ro,loop,threads=multi",
                                       "/medium/omarchy-root.sfs", str(self.mnt)]])

    def test_a_kernel_without_threads_still_mounts_it(self):
        self.mount(refuse_threads=True)
        self.assertEqual([c[4] for c in self.calls], ["ro,loop,threads=multi", "ro,loop"])

    def test_a_squashfs_without_the_image_is_an_error(self):
        def run(argv, **kwargs):
            return subprocess.CompletedProcess(argv, 0, "", "")

        with mock.patch.object(phases_impl.subprocess, "run", side_effect=run), \
             mock.patch.object(phases_impl.os.path, "ismount", return_value=False), \
             self.assertRaisesRegex(RuntimeError, "holds no omarchy-root.img"):
            phases_impl._mount_root_image(Path("/medium/omarchy-root.sfs"))


class WriteRootImageParallelTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.tmp)], check=False))
        self.tool = self.tmp / "omarchy-image-write"
        self.calls = self.tmp / "calls"
        patcher = mock.patch.object(phases_impl, "IMAGE_WRITE", self.tool)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.logged = []
        patcher = mock.patch.object(phases_impl, "info", self.logged.append)
        patcher.start()
        self.addCleanup(patcher.stop)

    def stub(self, status, stderr=""):
        self.tool.write_text(
            "#!/bin/bash\n"
            f'printf "%s\\n" "$*" >>"{self.calls}"\n'
            f"printf '{stderr}' >&2\n"
            f"exit {status}\n"
        )
        self.tool.chmod(0o755)

    def write(self):
        return phases_impl._write_root_image_parallel(Path("/run/archiso/bootmnt/arch/x86_64/omarchy-root.sfs"),
                                                      "/dev/mapper/root")

    def test_missing_tool_leaves_the_image_to_dd(self):
        self.assertFalse(self.write())

    def test_success_writes_the_image_and_logs_the_tool(self):
        self.stub(0, "omarchy-image-write: wrote 4.67 of 6.17 GiB\\n")
        self.assertTrue(self.write())
        self.assertEqual(self.calls.read_text(),
                         "write-squashfs /run/archiso/bootmnt/arch/x86_64/omarchy-root.sfs /dev/mapper/root\n")
        self.assertIn("› omarchy-image-write: wrote 4.67 of 6.17 GiB", self.logged)

    def test_the_tools_progress_reaches_the_caller_while_it_writes(self):
        self.tool.write_text('#!/bin/bash\necho "5 10" >"$OMARCHY_IMAGE_WRITE_PROGRESS"\nsleep 0.8\n')
        self.tool.chmod(0o755)
        seen = []
        self.assertTrue(phases_impl._write_root_image_parallel(
            Path("/run/archiso/bootmnt/arch/x86_64/omarchy-root.sfs"), "/dev/mapper/root", seen.append))
        self.assertEqual(set(seen), {0.5})

    def test_an_interrupt_stops_the_writer_too(self):
        pid_file = self.tmp / "pid"
        self.tool.write_text(
            "#!/bin/bash\n"
            f'echo $$ >"{pid_file}"\n'
            'echo "1 10" >"$OMARCHY_IMAGE_WRITE_PROGRESS"\n'
            "exec sleep 30\n"
        )
        self.tool.chmod(0o755)

        def interrupt(_done):
            raise KeyboardInterrupt

        with self.assertRaises(KeyboardInterrupt):
            phases_impl._write_root_image_parallel(
                Path("/run/archiso/bootmnt/arch/x86_64/omarchy-root.sfs"), "/dev/mapper/root", interrupt)
        pid = int(pid_file.read_text())
        # Reaped, not a zombie: kill(pid, 0) fails once the writer is gone.
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)

    def test_refused_image_falls_back_to_dd(self):
        self.stub(2, "omarchy-image-write: squashfs: the file ends in a fragment\\n")
        self.assertFalse(self.write())
        self.assertTrue(any("ends in a fragment" in line for line in self.logged))

    def test_failure_partway_is_an_error(self):
        self.stub(1, "omarchy-image-write: write at byte 4096: Input/output error\\n")
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            self.write()
        self.assertEqual(caught.exception.returncode, 1)
        self.assertIn("Input/output error", caught.exception.stderr)

    def test_killed_tool_is_an_error(self):
        self.stub(0)
        self.tool.write_text("#!/bin/bash\nkill -TERM $$\n")
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            self.write()
        self.assertEqual(caught.exception.returncode, -signal.SIGTERM)


class WriteRootImageDdTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.tmp)], check=False))
        patcher = mock.patch.object(phases_impl, "info", lambda _message: None)
        patcher.start()
        self.addCleanup(patcher.stop)
        # 5 MiB: two full 2 MiB dd blocks (the second all zeros) and a partial
        # one. Checking SEEK_HOLE catches conv=sparse on regular files, where
        # O_TRUNC would otherwise mask skipped blocks as readable zeros.
        self.raw = os.urandom(2 << 20) + bytes(2 << 20) + os.urandom(1 << 20)
        self.image = self.tmp / "omarchy-root.img"
        self.image.write_bytes(self.raw)
        self.target = self.tmp / "target"
        self.target.write_bytes(b"\xaa" * len(self.raw))

    def test_writes_the_image(self):
        phases_impl._write_root_image_dd(self.image, str(self.target))
        self.assertEqual(self.target.read_bytes(), self.raw)
        with open(self.target, "rb") as f:
            self.assertEqual(os.lseek(f.fileno(), 0, os.SEEK_HOLE), len(self.raw))

    def test_unreadable_image_is_an_error(self):
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            phases_impl._write_root_image_dd(self.tmp / "missing.img", str(self.target))
        self.assertEqual(caught.exception.cmd[0], "dd")

    def test_unwritable_target_is_an_error(self):
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            phases_impl._write_root_image_dd(self.image, str(self.tmp / "no" / "such" / "target"))
        self.assertEqual(caught.exception.cmd[0], "dd")


class OverlapLuksWithImageWriteTest(unittest.TestCase):
    def test_fails_closed_when_image_unavailable_and_honors_memory_headroom(self):
        from orchestrator import luks_calibration

        with mock.patch.object(phases_impl, "_root_image", side_effect=RuntimeError("no image")):
            self.assertFalse(phases_impl._can_overlap_luks_with_image_write())
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp) / "empty.sfs"
            empty.write_bytes(b"")
            with mock.patch.object(phases_impl, "_root_image", return_value=empty):
                self.assertFalse(phases_impl._can_overlap_luks_with_image_write())
            sized = Path(tmp) / "root.sfs"
            sized.write_bytes(b"\0" * 4096)
            with mock.patch.object(phases_impl, "_root_image", return_value=sized), \
                 mock.patch.object(luks_calibration, "memory_available",
                                   return_value=luks_calibration.ASYNC_MIN_MEMORY + 4), \
                 mock.patch.object(luks_calibration, "memory_free",
                                   return_value=luks_calibration.FREE_HEADROOM):
                self.assertTrue(phases_impl._can_overlap_luks_with_image_write())
            with mock.patch.object(phases_impl, "_root_image", return_value=sized), \
                 mock.patch.object(luks_calibration, "memory_available",
                                   return_value=luks_calibration.ASYNC_MIN_MEMORY + 4), \
                 mock.patch.object(luks_calibration, "memory_free",
                                   return_value=luks_calibration.FREE_HEADROOM - 1):
                self.assertFalse(phases_impl._can_overlap_luks_with_image_write())
            with mock.patch.object(phases_impl, "_root_image", return_value=sized), \
                 mock.patch.object(luks_calibration, "memory_available",
                                   return_value=luks_calibration.ASYNC_MIN_MEMORY), \
                 mock.patch.object(luks_calibration, "memory_free",
                                   return_value=luks_calibration.FREE_HEADROOM):
                self.assertFalse(phases_impl._can_overlap_luks_with_image_write())


if __name__ == "__main__":
    unittest.main()
