"""Unit tests for monotonic phase and install duration timing in orchestrator/phases.py."""

import json
import os
import sys
import tempfile
import time
import types
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "configs/airootfs/usr/share/omarchy-iso"))

from orchestrator import phases  # noqa: E402

try:
    from orchestrator import main as orchestrator_main, phases_impl  # noqa: E402
except ModuleNotFoundError:
    # Hosts outside Arch lack archinstall; stub only when genuinely absent.
    sys.modules["orchestrator.archinstall_adapter"] = types.ModuleType("orchestrator.archinstall_adapter")
    from orchestrator import main as orchestrator_main, phases_impl  # noqa: E402


class PhaseMonotonicTimingTest(unittest.TestCase):
    def test_duration_ignores_forward_wall_clock_step(self):
        # Wall clock jumps +3600s during phase 1 (e.g. NTP sync), while
        # monotonic advances 0.25s in phase 1 and 0.75s in phase 2.
        mono_now = [100.0]

        def make_phase(dt):
            def _fn(_ctx):
                mono_now[0] += dt
            return _fn

        wall_calls = [0]

        def fake_wall():
            wall_calls[0] += 1
            return 1700000000.0 if wall_calls[0] <= 2 else 1700003600.0

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ctx = types.SimpleNamespace(state_dir=root / "state", target=root / "mnt")
            with mock.patch.object(phases.time, "time", side_effect=fake_wall), \
                 mock.patch.object(phases.time, "monotonic", side_effect=lambda: mono_now[0]), \
                 mock.patch.object(phases, "info"), \
                 mock.patch.object(phases, "error"):
                phases.run(ctx, [("p1", make_phase(0.25)), ("p2", make_phase(0.75))])
            timing = json.loads((ctx.target / "var/log/omarchy-install-timing.json").read_text())

        self.assertAlmostEqual(timing["phases"][0]["elapsed"], 0.25, places=6)
        self.assertAlmostEqual(timing["phases"][1]["elapsed"], 0.75, places=6)
        self.assertAlmostEqual(timing["duration"], 1.0, places=6)
        self.assertAlmostEqual(timing["finished_at"] - timing["started_at"], 1.0, places=6)

    def test_duration_ignores_backward_wall_clock_step(self):
        # Wall clock jumps -600s mid-install; monotonic advances 2.5s total.
        mono_now = [500.0]

        def phase_fn(_ctx):
            mono_now[0] += 2.5

        wall_calls = [0]

        def fake_wall():
            wall_calls[0] += 1
            return 1700001000.0 if wall_calls[0] <= 2 else 1700000400.0

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ctx = types.SimpleNamespace(state_dir=root / "state", target=root / "mnt")
            with mock.patch.object(phases.time, "time", side_effect=fake_wall), \
                 mock.patch.object(phases.time, "monotonic", side_effect=lambda: mono_now[0]), \
                 mock.patch.object(phases, "info"), \
                 mock.patch.object(phases, "error"):
                phases.run(ctx, [("only", phase_fn)])
            timing = json.loads((ctx.target / "var/log/omarchy-install-timing.json").read_text())

        self.assertAlmostEqual(timing["phases"][0]["elapsed"], 2.5, places=6)
        self.assertAlmostEqual(timing["duration"], 2.5, places=6)
        self.assertAlmostEqual(timing["finished_at"] - timing["started_at"], 2.5, places=6)

    def test_failed_phase_records_monotonic_elapsed(self):
        mono_now = [10.0]

        def failing_phase(_ctx):
            mono_now[0] += 1.25
            raise RuntimeError("boom")

        wall_calls = [0]

        def fake_wall():
            wall_calls[0] += 1
            return 1700000000.0 if wall_calls[0] <= 2 else 1700007200.0

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ctx = types.SimpleNamespace(state_dir=root / "state", target=root / "mnt")
            with mock.patch.object(phases.time, "time", side_effect=fake_wall), \
                 mock.patch.object(phases.time, "monotonic", side_effect=lambda: mono_now[0]), \
                 mock.patch.object(phases, "info"), \
                 mock.patch.object(phases, "error"), \
                 mock.patch.object(phases.traceback, "print_exc"):
                with self.assertRaises(phases.PhaseError):
                    phases.run(ctx, [("broken", failing_phase)])
            state = json.loads((ctx.state_dir / "state.json").read_text())

        self.assertEqual(state["phases"][0]["status"], "failed")
        self.assertAlmostEqual(state["phases"][0]["elapsed"], 1.25, places=6)


    def test_records_phase_substeps_and_live_boot_seconds(self):
        mono_now = [10.0]

        def phase_with_steps(ctx):
            with phases.time_substep(ctx, "Partition and format"):
                mono_now[0] += 0.4
            with phases.time_substep(ctx, "Write root image"):
                mono_now[0] += 2.1

        def plain_phase(_ctx):
            mono_now[0] += 0.2

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            greeter_ready = root / "greeter-ready"
            greeter_ready.write_text("14.62\n")
            ctx = types.SimpleNamespace(state_dir=root / "state", target=root / "mnt", state={})
            with mock.patch.dict(os.environ, {}, clear=False), \
                 mock.patch.object(phases.time, "time", return_value=1700000000.0), \
                 mock.patch.object(phases.time, "monotonic", side_effect=lambda: mono_now[0]), \
                 mock.patch.object(phases, "GREETER_READY_FILE", greeter_ready), \
                 mock.patch.object(phases, "info"), \
                 mock.patch.object(phases, "error"):
                os.environ.pop("OMARCHY_GREETER_READY_FILE", None)
                phases.run(ctx, [("Installing Arch + Omarchy", phase_with_steps), ("Plain", plain_phase)])
            timing = json.loads((ctx.target / "var/log/omarchy-install-timing.json").read_text())

        self.assertAlmostEqual(timing["live_boot_seconds"], 14.62, places=2)
        self.assertEqual(
            [s["name"] for s in timing["phases"][0]["steps"]],
            ["Partition and format", "Write root image"],
        )
        self.assertAlmostEqual(timing["phases"][0]["steps"][0]["elapsed"], 0.4, places=6)
        self.assertAlmostEqual(timing["phases"][0]["steps"][1]["elapsed"], 2.1, places=6)
        self.assertNotIn("steps", timing["phases"][1])

    def test_live_boot_seconds_omitted_when_marker_invalid(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bad = root / "greeter-ready"
            bad.write_text("not-a-number\n")
            ctx = types.SimpleNamespace(state_dir=root / "state", target=root / "mnt", state={})
            with mock.patch.dict(os.environ, {}, clear=False), \
                 mock.patch.object(phases.time, "time", return_value=1700000000.0), \
                 mock.patch.object(phases.time, "monotonic", side_effect=[1.0, 1.0, 2.0, 2.0]), \
                 mock.patch.object(phases, "GREETER_READY_FILE", bad), \
                 mock.patch.object(phases, "info"), \
                 mock.patch.object(phases, "error"):
                os.environ.pop("OMARCHY_GREETER_READY_FILE", None)
                phases.run(ctx, [("only", lambda _c: None)])
            timing = json.loads((ctx.target / "var/log/omarchy-install-timing.json").read_text())

        self.assertNotIn("live_boot_seconds", timing)

    def test_finalize_boot_and_user_records_both_parallel_substeps_in_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ctx = types.SimpleNamespace(
                state_dir=root / "state",
                target=root / "mnt",
                defer_provisioning=False,
                log_path=None,
                state={},
            )

            def fake_boot(_ctx):
                time.sleep(0.02)

            def fake_user(_ctx, private_mounts=False):
                self.assertTrue(private_mounts)
                time.sleep(0.01)

            with mock.patch.dict(os.environ, {}, clear=False), \
                 mock.patch.object(phases_impl, "finalize_boot", side_effect=fake_boot), \
                 mock.patch.object(phases_impl, "run_chroot_finalizer", side_effect=fake_user), \
                 mock.patch.object(phases, "info"), \
                 mock.patch.object(phases, "error"):
                os.environ.pop("OMARCHY_SERIAL_FINALIZE", None)
                phases.run(ctx, [("Finalizing boot and user", phases_impl.finalize_boot_and_user)])
            timing = json.loads((ctx.target / "var/log/omarchy-install-timing.json").read_text())

        steps = timing["phases"][0]["steps"]
        self.assertEqual([s["name"] for s in steps], ["Finalize boot", "Provision user"])
        self.assertTrue(all(s.get("parallel") is True for s in steps))
        self.assertGreater(steps[0]["elapsed"], 0.0)
        self.assertGreater(steps[1]["elapsed"], 0.0)

    def test_finalize_boot_and_user_serial_omits_parallel_flag(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ctx = types.SimpleNamespace(
                state_dir=root / "state",
                target=root / "mnt",
                defer_provisioning=False,
                log_path=None,
                state={},
            )
            with mock.patch.dict(os.environ, {"OMARCHY_SERIAL_FINALIZE": "1"}, clear=False), \
                 mock.patch.object(phases_impl, "finalize_boot"), \
                 mock.patch.object(phases_impl, "run_chroot_finalizer"), \
                 mock.patch.object(phases, "info"), \
                 mock.patch.object(phases, "error"):
                phases.run(ctx, [("Finalizing boot and user", phases_impl.finalize_boot_and_user)])
            timing = json.loads((ctx.target / "var/log/omarchy-install-timing.json").read_text())

        steps = timing["phases"][0]["steps"]
        self.assertEqual([s["name"] for s in steps], ["Finalize boot", "Provision user"])
        self.assertTrue(all("parallel" not in s for s in steps))


class ConditionalBuildPhasesTest(unittest.TestCase):
    def _make_ctx(self, target, **overrides):
        defaults = dict(
            target=target,
            state_dir=target / "state",
            defer_provisioning=False,
            authorized_keys_path=None,
            tailscale_authkey_path=None,
            oem_dir=None,
            state={},
        )
        defaults.update(overrides)
        return types.SimpleNamespace(**defaults)

    def test_disk_config_is_checked_before_the_target_is_released(self):
        with tempfile.TemporaryDirectory() as tmp:
            ctx = self._make_ctx(Path(tmp))
            steps = [fn for _, fn in orchestrator_main.build_phases(ctx)]

        self.assertLess(steps.index(phases_impl.prepare_live), steps.index(phases_impl.prepare_install_target))

    def test_optional_phases_omitted_when_unconfigured(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ctx = self._make_ctx(root)
            with mock.patch.object(phases_impl, "NODE_PACKAGES_DIR", root / "empty-node"), \
                 mock.patch.object(phases_impl, "DEV_SSH_SCRIPT", root / "no-dev-ssh"):
                names = [name for name, _ in orchestrator_main.build_phases(ctx)]

        self.assertNotIn("Staging provisioning", names)
        self.assertNotIn("Configuring SSH access", names)
        self.assertNotIn("Configuring Tailscale", names)
        self.assertIn("Configuring login", names)
        self.assertIn("Configuring DNS resolver", names)

    def test_optional_phases_included_when_configured(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            keys = root / "authorized_keys"
            keys.write_text("ssh-ed25519 AAAA test\n")
            ts = root / "tailscale_authkey"
            ts.write_text("tskey-auth-123\n")
            ctx = self._make_ctx(
                root,
                defer_provisioning=True,
                authorized_keys_path=keys,
                tailscale_authkey_path=ts,
            )
            with mock.patch.object(phases_impl, "NODE_PACKAGES_DIR", root / "empty-node"), \
                 mock.patch.object(phases_impl, "DEV_SSH_SCRIPT", root / "no-dev-ssh"):
                names = [name for name, _ in orchestrator_main.build_phases(ctx)]

        self.assertIn("Staging provisioning", names)
        self.assertIn("Configuring SSH access", names)
        self.assertIn("Configuring Tailscale", names)
        self.assertLess(names.index("Staging provisioning"), names.index("Finalizing boot and user"))
        self.assertLess(names.index("Configuring login"), names.index("Configuring SSH access"))
        self.assertLess(names.index("Configuring SSH access"), names.index("Configuring Tailscale"))


if __name__ == "__main__":
    unittest.main()
