"""Phase state machine. Each phase is a (name, callable) pair; callables take
the InstallContext and either return cleanly or raise to abort the install."""

from __future__ import annotations

import json
import math
import os
import time
import traceback
from collections.abc import Callable
from contextlib import contextmanager
from pathlib import Path

from .context import InstallContext, hw_platform
from .ui import error, info


PhaseFn = Callable[[InstallContext], None]

GREETER_READY_FILE = Path("/run/omarchy-iso/greeter-ready")


class PhaseError(Exception):
    """Raised when a phase fails. Wrapped with the phase name."""


def record_step(
    ctx: InstallContext, name: str, elapsed: float, *, parallel: bool = False
) -> None:
    """Record a named sub-step duration on the active phase, if any."""
    state = getattr(ctx, "state", None)
    if not isinstance(state, dict):
        return
    steps = state.get("_phase_steps")
    if steps is not None:
        entry: dict[str, object] = {"name": name, "elapsed": elapsed}
        if parallel:
            entry["parallel"] = True
        steps.append(entry)


@contextmanager
def time_substep(ctx: InstallContext, name: str):
    started = time.monotonic()
    try:
        yield
    finally:
        record_step(ctx, name, time.monotonic() - started)


def _live_boot_seconds() -> float | None:
    env_path = os.environ.get("OMARCHY_GREETER_READY_FILE")
    marker = Path(env_path) if env_path else GREETER_READY_FILE
    try:
        value = float(marker.read_text().strip())
    except (OSError, ValueError):
        return None
    if not (math.isfinite(value) and value > 0):
        return None
    return value


def run(ctx: InstallContext, phases: list[tuple[str, PhaseFn]]) -> None:
    ctx.state_dir.mkdir(parents=True, exist_ok=True)
    state_path = ctx.state_dir / "state.json"
    # Measure durations on the monotonic clock so a mid-install NTP or timezone
    # wall-clock step cannot skew phase elapsed times or the reported total.
    run_mono_start = time.monotonic()
    state: dict = {
        "started_at": time.time(),
        # The dashboard counts packages under <target>/var/lib/pacman/local;
        # publish the path rather than have the UI assume /mnt.
        "target": str(ctx.target),
        "total_phases": len(phases),
        "current_index": 0,
        "current_phase": "Starting installation",
        "phases": [],
    }
    live_boot = _live_boot_seconds()
    if live_boot is not None:
        state["live_boot_seconds"] = live_boot
    write_state(state_path, state)

    ctx_state = getattr(ctx, "state", None)
    if not isinstance(ctx_state, dict):
        ctx_state = None

    for index, (name, fn) in enumerate(phases):
        state["current_index"] = index
        state["current_phase"] = name
        state["phase_started_at"] = time.time()
        # Phases that can measure themselves (the root image unpack) publish
        # phase_progress for the dashboard; it means nothing across phases.
        state.pop("phase_progress", None)
        write_state(state_path, state)

        info(f"› {name}")
        steps: list[dict[str, object]] = []
        if ctx_state is not None:
            ctx_state["_phase_steps"] = steps
        started = time.monotonic()
        try:
            fn(ctx)
        except Exception as exc:  # noqa: BLE001
            elapsed = time.monotonic() - started
            entry: dict[str, object] = {
                "name": name,
                "status": "failed",
                "elapsed": elapsed,
                "error": str(exc),
            }
            if steps:
                entry["steps"] = steps
            state["phases"].append(entry)
            write_state(state_path, state)

            error(f"Phase '{name}' failed after {elapsed:.1f}s: {exc}")
            traceback.print_exc()
            raise PhaseError(f"phase {name} failed: {exc}") from exc
        finally:
            if ctx_state is not None:
                ctx_state.pop("_phase_steps", None)

        elapsed = time.monotonic() - started
        entry = {"name": name, "status": "ok", "elapsed": elapsed}
        if steps:
            entry["steps"] = steps
        state["phases"].append(entry)
        write_state(state_path, state)

    duration = time.monotonic() - run_mono_start
    state["current_index"] = max(len(phases) - 1, 0)
    state["current_phase"] = "Installation complete"
    state["duration"] = duration
    state["finished_at"] = state["started_at"] + duration
    # Expected vs actual for the bar's denominator, so drift is visible in
    # acceptance runs rather than only by watching a bar creep.
    state["installed_packages"] = _installed_package_count(ctx.target)
    state["expected_packages"] = _expected_package_count()
    write_state(state_path, state)

    timing_path = ctx.target / "var" / "log" / "omarchy-install-timing.json"
    timing_path.parent.mkdir(parents=True, exist_ok=True)
    write_state(timing_path, state)


def _installed_package_count(target: Path) -> int:
    """Packages libalpm installed into the target — one directory each under
    local/, which is what the dashboard counts live."""
    local_db = target / "var" / "lib" / "pacman" / "local"
    try:
        with os.scandir(local_db) as entries:
            return sum(1 for entry in entries if entry.is_dir())
    except OSError:
        return 0


def _expected_package_count(share: Path = Path("/usr/share/omarchy-iso")) -> int:
    # The count for the default set this machine's platform gets, where the
    # image carries one; the plain set's otherwise.
    detected = hw_platform()
    path = share / f"expected-packages.{detected}"
    if not (detected and path.is_file()):
        path = share / "expected-packages"
    try:
        return int(path.read_text().split()[0])
    except (OSError, ValueError, IndexError):
        return 0


def write_state(path: Path, state: dict) -> None:
    # Dashboard polls this file while phases update it. Write atomically so the
    # reader never observes a truncated/partial JSON document and resets UI.
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.write_text(json.dumps(state, indent=2, default=str))
    tmp.replace(path)
