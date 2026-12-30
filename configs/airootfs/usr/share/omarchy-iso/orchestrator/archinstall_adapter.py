# Integration with archinstall (https://github.com/archlinux/archinstall,
# GPL-3.0-only, by the archinstall contributors): this module subclasses its
# Installer, patches private methods of it, and follows its guided installer
# (archinstall/scripts/guided.py). Attribution as omacom/omarchy-iso#202 asks.
"""Thin compatibility wall around the archinstall Python library.

ONLY this module imports from archinstall. Everything else uses these helpers.
If archinstall's API churns, the blast radius is contained here.

Tested against archinstall 4.4 and 4.5 (Python 3.14).

The canonical call sequence (mirrored from archinstall.scripts.guided.py) is:

    FilesystemHandler(disk_config).perform_filesystem_operations()
    with Installer(mountpoint, disk_config, kernels=, silent=) as inst:
        # guided.py:84-85 SKIPS this for DiskLayoutType.Pre_mount — pre-mounted
        # configs do their own mounting before the Installer context opens.
        if disk_config.config_type != DiskLayoutType.Pre_mount:
            inst.mount_ordered_layout()
        sanity_check(inst)
        inst.generate_key_files()
        inst.set_mirrors(handler, mirror_config, on_target=False)
        inst.minimal_installation(...)                # base + linux pacstrap
                                                      # (we unpack the root image
                                                      # and run install_base_delta
                                                      # instead; see below)
        inst.set_mirrors(handler, mirror_config, on_target=True)
        inst.setup_swap(algo=...)
        inst.create_users(users)
        inst.add_additional_packages(packages)
        inst.set_timezone(tz)
        inst.activate_time_synchronization()
        inst.set_user_password(root_user)
        inst.enable_service(services)
        inst.genfstab()

Our orchestrator installs Omarchy's Limine files directly instead of invoking
archinstall's bootloader helper, so EFI paths and efibootmgr labels are ours
from the start.
"""

from __future__ import annotations

import importlib
import json
import os
import threading
import time
from contextlib import contextmanager
from pathlib import Path
from typing import Callable, Iterable, Iterator

# Imports are top-level so a missing/incompatible archinstall surfaces at
# orchestrator startup, not deep inside a phase.
from archinstall.lib.args import ArchConfig, ArchConfigHandler
from archinstall.lib.authentication.authentication_handler import AuthenticationHandler
from archinstall.lib.disk.filesystem import FilesystemHandler
from archinstall.lib.disk.utils import get_parent_device_path, get_unique_path_for_device, udev_sync
from archinstall.lib.hardware import SysInfo
from archinstall.lib.installer import Installer
from archinstall.lib.mirror.mirror_handler import MirrorListHandler
from archinstall.lib.models import Bootloader
from archinstall.lib.models.device import DiskLayoutType
from archinstall.lib.pacman.config import PacmanConfig
from archinstall.lib.models.users import User

from . import disk_udev
from .command import capture
from .context import hw_platform
from .ui import info

# The archinstall this adapter is written and tested against. luks_tuning and
# _filesystem_step_tweaks replace archinstall internals (Luks2's methods, the
# device handler's, and parted's Disk.commit, which archinstall calls), and
# install_base_delta calls private Installer methods;
# none of that is a stable API. The ISO pins archinstall in its offline
# mirror, so another version means the ISO build picked up a new release:
# stop at startup and say so, before a replaced internal misbehaves in the
# middle of an install. OMARCHY_ARCHINSTALL_UNTESTED=1 runs anyway, which is
# how a new release gets tried.
# Releases whose internals this module was checked against (major.minor).
TESTED_ARCHINSTALL = ("4.4", "4.5")
# Set by a --thor image build: linux-firmware splits that stand in for the meta.
FIRMWARE_SPLITS_FILE = Path("/usr/share/omarchy-iso/linux-firmware-splits")


def check_archinstall_version(version: str | None = None) -> None:
    if version is None:
        from importlib.metadata import PackageNotFoundError, version as package_version
        try:
            version = package_version("archinstall")
        except PackageNotFoundError:
            version = "unknown"
    if ".".join(version.split(".")[:2]) in TESTED_ARCHINSTALL:
        return
    message = (
        f"archinstall {version} is installed, but this installer is tested against "
        f"archinstall {' and '.join(TESTED_ARCHINSTALL)}: it replaces archinstall internals that "
        f"change between releases (orchestrator/archinstall_adapter.py)"
    )
    if os.environ.get("OMARCHY_ARCHINSTALL_UNTESTED") == "1":
        info(f"› {message}; running anyway (OMARCHY_ARCHINSTALL_UNTESTED=1)")
        return
    raise RuntimeError(f"{message}. Set OMARCHY_ARCHINSTALL_UNTESTED=1 to try it anyway.")


check_archinstall_version()

from . import luks_tuning  # noqa: E402 - patches archinstall only after the check
luks_tuning.apply()
defer_argon2_keyslot = luks_tuning.defer_argon2_keyslot


def load_arch_config(config_path: Path, creds_path: Path) -> ArchConfigHandler:
    """Build an ArchConfigHandler from on-disk JSON.

    archinstall's ArchConfigHandler reads --config / --creds from sys.argv
    via argparse at construction time (lib/args.py:_parse_args). It does
    NOT consult env vars for these paths. We can't pass them on our real
    argv because the wrapper strips them before exec'ing Python (so other
    archinstall arg-parsing code doesn't choke on our flags), so we hand
    archinstall a synthetic argv just for this call.
    """
    import sys
    saved_argv = sys.argv
    sys.argv = [
        saved_argv[0] if saved_argv else "omarchy-iso-install",
        "--config", str(config_path),
        "--creds", str(creds_path),
    ]
    try:
        handler = ArchConfigHandler()
    finally:
        sys.argv = saved_argv
    _verify_disk_modifications_loaded(config_path, handler.config)
    return handler


def _verify_disk_modifications_loaded(config_path: Path, arch_config: ArchConfig) -> None:
    """Refuse to proceed if archinstall silently dropped a configured disk.

    archinstall's DiskLayoutConfiguration.parse_arg skips any device_modification
    whose device path is absent from DeviceHandler's map without raising, so
    FilesystemHandler later logs "No modifications required" and the install
    spills into the live ISO's root.
    """
    raw = json.loads(config_path.read_text())
    expected = [
        mod["device"]
        for mod in (raw.get("disk_config") or {}).get("device_modifications") or []
        if isinstance(mod, dict) and mod.get("device")
    ]
    if not expected:
        return
    disk_config = getattr(arch_config, "disk_config", None)
    parsed = getattr(disk_config, "device_modifications", None) or []
    parsed_paths = {
        str(mod.device.device_info.path)
        for mod in parsed
        if getattr(getattr(mod, "device", None), "device_info", None)
        and getattr(mod.device.device_info, "path", None)
    }
    missing = [dev for dev in expected if dev not in parsed_paths]
    if missing:
        raise RuntimeError(
            f"archinstall dropped configured install device(s): {', '.join(missing)}"
        )


def make_mirror_handler(offline: bool = True) -> MirrorListHandler:
    return MirrorListHandler(offline=offline, verbose=False)


# How long a committed partition table may take to show up as device nodes.
PARTITION_NODES_TIMEOUT = 10.0

# Re-exports / delegates to orchestrator.disk_udev (kept here so existing tests
# patching module attributes continue to intercept the watchdog cleanly).
_SETTLE_NUDGE_DELAYS = disk_udev.SETTLE_NUDGE_DELAYS
_SYS_BLOCK = disk_udev.SYS_BLOCK
_whole_disk_block_device = disk_udev.whole_disk_block_device


def _nudge_if_disk_unlocked(disk_path: str, done: threading.Event | None = None) -> bool:
    return disk_udev.nudge_if_disk_unlocked(
        disk_path,
        done,
        whole_disk_fn=_whole_disk_block_device,
        sys_block=_SYS_BLOCK,
    )


def _settle_disk(disk_path: str | None, settle_fn: Callable[[], object]):
    return disk_udev.settle_disk(
        disk_path,
        settle_fn,
        delays=_SETTLE_NUDGE_DELAYS,
        nudge_fn=_nudge_if_disk_unlocked,
    )


_MAPPER_DIR = Path("/dev/mapper")


def _all_partitions(arch_config: ArchConfig) -> list:
    disk_config = getattr(arch_config, "disk_config", None)
    if not disk_config or getattr(disk_config, "lvm_config", None):
        return []
    parts = []
    for mod in getattr(disk_config, "device_modifications", None) or ():
        parts.extend(getattr(mod, "partitions", None) or ())
    return parts


def has_single_throwaway_root_btrfs(arch_config: ArchConfig) -> bool:
    """True when the disk layout has a single newly-formatted LUKS Btrfs
    partition carrying the / (@) root subvolume and only regular non-swap
    unencrypted non-Btrfs partitions beside it, with LUKS kept open so
    _place_root_image can write directly to the root mapper without a
    throwaway mkfs.btrfs, subvolume creation, or mount cycle."""
    if (
        os.environ.get("OMARCHY_LUKS_TUNING", "1") != "1"
        or os.environ.get("OMARCHY_LUKS_KEEP_OPEN", "1") != "1"
    ):
        return False
    parts = _all_partitions(arch_config)
    if not parts:
        return False
    enc = getattr(arch_config.disk_config, "disk_encryption", None)
    enc_type = getattr(getattr(enc, "encryption_type", None), "value", None)
    enc_parts = list(getattr(enc, "partitions", None) or ()) if enc is not None else []
    if enc_type != "luks":
        return False

    btrfs_parts = []
    for part in parts:
        if getattr(part, "is_delete", lambda: False)():
            return False
        fs_val = getattr(getattr(part, "fs_type", None), "value", None)
        if fs_val == "btrfs":
            btrfs_parts.append(part)
        elif part.is_swap() or not part.mountpoint or not fs_val:
            return False
    if len(btrfs_parts) != 1:
        return False
    root_part = btrfs_parts[0]
    if not getattr(root_part, "is_create_or_modify", lambda: True)():
        return False
    if enc_parts != [root_part]:
        return False
    subvols = getattr(root_part, "btrfs_subvols", None) or []
    return any(
        getattr(sv, "mountpoint", None) == Path("/") and str(getattr(sv, "name", "")).strip("/") == "@"
        for sv in subvols
    )


def plan_throwaway_root_mounts(arch_config: ArchConfig, target: Path) -> tuple[list[dict], str] | None:
    """Build the mount table _place_root_image expects for a single-Btrfs LUKS
    layout whose throwaway mkfs.btrfs and mount_ordered_layout were skipped."""
    if not has_single_throwaway_root_btrfs(arch_config):
        return None
    parts = _all_partitions(arch_config)
    root_part = next(p for p in parts if getattr(getattr(p, "fs_type", None), "value", None) == "btrfs")
    if not root_part.mapper_name:
        return None
    root_device = str(_MAPPER_DIR / root_part.mapper_name)
    if not Path(root_device).exists():
        return None

    mounts: list[dict] = []
    base_opts = list(getattr(root_part, "mount_options", None) or ())
    subvols = [sv for sv in (getattr(root_part, "btrfs_subvols", None) or ()) if getattr(sv, "mountpoint", None)]
    for sv in subvols:
        name = str(sv.name).strip("/")
        rel = str(sv.mountpoint).lstrip("/")
        mp = target / rel if rel else target
        opts = ",".join(["rw", *base_opts, f"subvol=/{name}"])
        mounts.append({
            "target": str(mp),
            "source": f"{root_device}[/{name}]",
            "fstype": "btrfs",
            "options": opts,
        })

    for part in parts:
        if part is root_part:
            continue
        if not part.dev_path or not part.mountpoint:
            return None
        rel = str(part.mountpoint).lstrip("/")
        mp = target / rel if rel else target
        fs_val = getattr(getattr(part, "fs_type", None), "value", "")
        fstype = "vfat" if fs_val in ("fat32", "fat16", "fat12") else fs_val
        opts_list = list(getattr(part, "mount_options", None) or ())
        if part.is_efi():
            opts_list = list(dict.fromkeys([*opts_list, "fmask=0177", "dmask=0077"]))
        opts = ",".join(["rw", *opts_list])
        mounts.append({
            "target": str(mp),
            "source": str(part.dev_path),
            "fstype": fstype,
            "options": opts,
        })

    mounts.sort(key=lambda m: Path(m["target"]).parts)
    return mounts, root_device


@contextmanager
def _filesystem_step_tweaks(throwaway_root_fs: bool, *, skip_root_btrfs: bool = False) -> Iterator[None]:
    """Time the pieces of archinstall's filesystem step, and keep mkfs.btrfs
    from discarding the whole device when the filesystem it makes is thrown
    away.

    The step is one number in the log (2.0 s in a VM, 4.4 s on an XPS 16,
    22.2 s on a ThinkPad E14), which cannot say which piece cost what, so
    every piece logs its own [step] line.

    mkfs.btrfs TRIMs the entire device before it formats (mkfs.btrfs(8), -K
    to skip). On a virtual disk that is instant; on a 1 TB laptop SSD behind
    dm-crypt it takes seconds, and much longer on a DRAM-less drive. When a
    root image is about to be written over that filesystem the TRIM only
    delays the install: the image lands two seconds later, and the
    orchestrator stages a one-time first-boot trim for the filesystem's free
    space (phases_impl.stage_first_boot_trim). Nothing else about the step
    changes.

    archinstall's partition() runs wipefs on each new partition the moment
    parted's commit returns. parted closing the disk after writing the table
    makes udevd re-read it (BLKRRPART, from its inotify watch on the disk),
    which drops every partition and adds them back. When the re-read gets
    there before wipefs opens the partition, wipefs finds no /dev/vda1
    ("probing initialization failed: No such file or directory"); that
    failed about half of CI's BIOS installs. So the commit is followed by
    udevadm settle, which waits for the re-read, and then by a wait for every
    partition node of the disk.

    Everything here is best effort. If archinstall moves one of these names
    the step runs exactly as before, untimed and with the TRIM."""
    try:
        import archinstall.lib.disk.device_handler as dh_module
        import archinstall.lib.disk.filesystem as fs_module
        import parted
        from archinstall.lib.disk.luks import Luks2
        from archinstall.lib.models.device import FilesystemType
        from .phases_impl import _time_step
        device_handler = dh_module.device_handler
    except Exception as exc:  # pragma: no cover - depends on the archinstall release
        info(f"› filesystem step runs untimed ({exc})")
        yield
        return

    instance_patches: list[str] = []
    luks_originals: dict[str, object] = {}
    commit_original = None
    settle = {"calls": 0, "seconds": 0.0, "durations": []}
    settle_originals: dict[object, object] = {}

    def timed(original, label):
        def wrapper(*args, **kwargs):
            with _time_step(label):
                return original(*args, **kwargs)
        return wrapper

    def format_wrapper(original):
        takes_options = _method_accepts(original, "additional_parted_options")

        def wrapper(fs_type, path, additional_parted_options=None, *args, **kwargs):
            if skip_root_btrfs and fs_type == FilesystemType.BTRFS:
                with _time_step("FS.mkfs.btrfs (skipped: root image overwrites)"):
                    return None
            options = list(additional_parted_options or [])
            if throwaway_root_fs and takes_options and fs_type == FilesystemType.BTRFS and "-K" not in options:
                options.append("-K")
            label = f"FS.mkfs.{getattr(fs_type, 'value', fs_type)}" + (" -K (no whole-device TRIM)" if "-K" in options else "")
            with _time_step(label):
                if takes_options:
                    return original(fs_type, path, options, *args, **kwargs)
                return original(fs_type, path, *args, **kwargs)
        return wrapper

    def subvolumes_wrapper(original):
        def wrapper(*args, **kwargs):
            if skip_root_btrfs:
                with _time_step("FS.create_btrfs_subvolumes (skipped: root image creates layout)"):
                    return None
            with _time_step("FS.create_btrfs_subvolumes"):
                return original(*args, **kwargs)
        return wrapper

    def luks_wrapper(function, label):
        def wrapper(self, *args, **kwargs):
            with _time_step(label):
                return function(self, *args, **kwargs)
        return wrapper

    def settle_wrapper(original):
        def wrapper(*args, **kwargs):
            started = time.monotonic()
            try:
                return original(*args, **kwargs)
            finally:
                elapsed = time.monotonic() - started
                settle["calls"] += 1
                settle["seconds"] += elapsed
                settle["durations"].append(elapsed)
        return wrapper

    def commit_wrapper(original):
        def wrapper(disk, *args, **kwargs):
            result = original(disk, *args, **kwargs)
            disk_path = getattr(getattr(disk, "device", None), "path", None)
            _settle_disk(disk_path, dh_module.udev_sync)
            nodes = [Path(partition.path) for partition in disk.partitions]
            deadline = time.monotonic() + PARTITION_NODES_TIMEOUT
            while missing := [str(node) for node in nodes if not node.exists()]:
                if time.monotonic() >= deadline:
                    raise RuntimeError(
                        f"partition table on {disk.device.path} written, but {', '.join(missing)} "
                        f"did not appear within {PARTITION_NODES_TIMEOUT:g}s"
                    )
                time.sleep(0.05)
            return result
        return wrapper

    try:
        original_partition = getattr(device_handler, "partition", None)
        if callable(original_partition):
            device_handler.partition = timed(original_partition, "FS.partition")
            instance_patches.append("partition")
        original_subvols = getattr(device_handler, "create_btrfs_volumes", None)
        if callable(original_subvols):
            device_handler.create_btrfs_volumes = subvolumes_wrapper(original_subvols)
            instance_patches.append("create_btrfs_volumes")
        original_format = getattr(device_handler, "format", None)
        if callable(original_format):
            device_handler.format = format_wrapper(original_format)
            instance_patches.append("format")
        for name, label in (("encrypt", "FS.luksFormat"), ("unlock", "FS.luks_open")):
            function = Luks2.__dict__.get(name)
            if callable(function):
                luks_originals[name] = function
                setattr(Luks2, name, luks_wrapper(function, label))
        for module in (dh_module, fs_module):
            if callable(getattr(module, "udev_sync", None)):
                settle_originals[module] = module.udev_sync
                module.udev_sync = settle_wrapper(module.udev_sync)
        if callable(parted.Disk.__dict__.get("commit")) and callable(getattr(dh_module, "udev_sync", None)):
            commit_original = parted.Disk.__dict__["commit"]
            parted.Disk.commit = commit_wrapper(commit_original)
        yield
    finally:
        for name in instance_patches:
            try:
                delattr(device_handler, name)
            except AttributeError:
                pass
        for name, function in luks_originals.items():
            setattr(Luks2, name, function)
        if commit_original is not None:
            parted.Disk.commit = commit_original
        for module, function in settle_originals.items():
            module.udev_sync = function
        if settle["seconds"] >= 0.05:
            per_call = ", ".join(f"{d:.3f}s" for d in settle["durations"])
            info(f"[step] FS.udevadm settle ({settle['calls']} calls: {per_call}): {settle['seconds']:.6f}s")


def _write_locale_conf_for_prebuilt(installer, locale_config) -> bool:
    """Write /etc/locale.conf when the root image already compiled this locale.

    archinstall's set_locale finds the chosen locale by matching a *commented*
    line in /etc/locale.gen (`re.compile(rf'#{lang}(\\.{encoding})?{modifier} {encoding}')`),
    uncomments it, runs locale-gen, and only then writes locale.conf. The
    root image ships en_US.UTF-8 already uncommented and already compiled
    (build-root-image.sh does that to save 0.77 s of locale-gen at install), so
    calling set_locale first logs "ERROR - Invalid locale" and returns False.

    Check locale.gen first: if the locale is already enabled there, write
    /etc/locale.conf directly and skip set_locale. Anything else falls through
    to archinstall's set_locale to uncomment and compile it.
    """
    target = Path(installer.target)
    locale_gen = target / "etc" / "locale.gen"
    if not locale_gen.is_file():
        return False
    lang, encoding = locale_config.sys_lang, locale_config.sys_enc
    # sys_lang may or may not already carry the encoding ("en_US" vs
    # "en_US.UTF-8"); accept the entry either way, as set_locale's regex does.
    wanted = {f"{lang} {encoding}", f"{lang}.{encoding} {encoding}"}
    enabled = next(
        (line.split()[0] for line in locale_gen.read_text().splitlines()
         if not line.startswith("#") and line.strip() in wanted),
        None,
    )
    if not enabled:
        return False
    (target / "etc" / "locale.conf").write_text(f"LANG={enabled}\n")
    info(f"› locale {enabled} is already compiled into the image; wrote locale.conf directly")
    return True


def perform_filesystem_operations(
    arch_config: ArchConfig,
    throwaway_root_fs: bool = False,
    *,
    skip_root_btrfs: bool = False,
) -> None:
    """Partition, format, encrypt. archinstall's FilesystemHandler is its own
    object (separate from Installer) so we run it before opening the
    Installer context manager.

    parted's partition-table commit races udev: the disk wipe and the first
    BLKPG partition registration trigger probes that briefly hold the disk
    open, and the kernel then refuses to register the remaining partitions
    (_ped.IOException: "Partition(s) ... have been written, but we have been
    unable to inform the kernel"). The table is written correctly when that
    happens — only the kernel's view is stale — so settle udev and redo the
    operations. The wipe/partition/format sequence is idempotent."""
    if not arch_config.disk_config:
        raise RuntimeError("disk_config missing from arch config")

    handler = FilesystemHandler(arch_config.disk_config)

    # archinstall's perform_filesystem_operations defaults to a ~4.5s
    # "5...4...3...2...1" countdown (FilesystemHandler._final_warning) before it
    # wipes the disk. That warning is meant for its interactive TUI; in our
    # orchestrated install it renders nowhere and just sleeps. Suppress it when
    # the running archinstall still takes the flag — newer releases dropped both
    # the countdown and the parameter, so only pass it when it's accepted.
    fs_kwargs = (
        {"show_countdown": False}
        if _method_accepts(handler.perform_filesystem_operations, "show_countdown")
        else {}
    )

    attempts = 3
    with _filesystem_step_tweaks(throwaway_root_fs, skip_root_btrfs=skip_root_btrfs):
        for attempt in range(1, attempts + 1):
            t0 = time.monotonic()
            udev_sync()
            elapsed = time.monotonic() - t0
            if elapsed >= 0.05:
                info(f"[step] FS.pre_attempt_udev_sync: {elapsed:.6f}s")
            try:
                handler.perform_filesystem_operations(**fs_kwargs)
                return
            except Exception as exc:
                if attempt == attempts or "unable to inform the kernel" not in str(exc):
                    _log_disk_state(arch_config)
                    raise
                info(f"› partition commit lost a udev race (attempt {attempt}/{attempts}); retrying")


class OmarchyInstaller(Installer):
    """archinstall's Installer, without its request to report our failures.

    Installer.__exit__ answers any exception inside `with Installer(...)` with
    "Please submit this issue (and file) to
    https://github.com/archlinux/archinstall/issues". Most of what runs in that
    block here is Omarchy's own install (the root image, Limine, efibootmgr),
    so Omarchy's failures would be filed with archinstall
    (archlinux/archinstall#4773: an efibootmgr refusal in phases_impl). The
    phase runner reports a failure itself, with its own log; on the way out
    this keeps only archinstall's copy of its log to the install medium."""

    def __exit__(self, exc_type, exc_value, traceback):
        if exc_type is None:
            started = time.monotonic()
            # archinstall's Installer.__exit__ calls os.sync() after
            # post_install_check(). The target stays mounted for Phases 4-6 and
            # is synced on final unmount, so flushing every dirty page mid-install
            # stalls the critical path (~80 ms on NVMe) for no safety gain.
            saved_sync = os.sync
            os.sync = lambda: None
            try:
                return super().__exit__(exc_type, exc_value, traceback)
            finally:
                os.sync = saved_sync
                elapsed = time.monotonic() - started
                if elapsed >= 0.05:
                    info(f"[step] STEP.installer_exit (sync + post_install_check): {elapsed:.6f}s")
        sync_log = getattr(self, "sync_log_to_install_medium", None)
        if sync_log is not None:
            sync_log()
        return None


def _log_disk_state(arch_config: ArchConfig) -> None:
    """Write what the disk looked like when archinstall gave up on it into the
    install log: the support log is all a report arrives with, and by then the
    machine has been rebooted out of the state that explains it."""
    try:
        for mod in arch_config.disk_config.device_modifications:
            _log_one_disk_state(str(mod.device.device_info.path))
    except Exception as exc:  # noqa: BLE001 -- the failure being explained wins
        info(f"› could not record the disk state: {exc}")


# A failing disk can stall a read; the install error waits on these, so none
# gets more than a few seconds.
def _bounded(cmd: list[str]):
    return capture(["timeout", "--kill-after=5", "10", *cmd])


def _log_one_disk_state(disk: str) -> None:
    commands = [["lsblk", "-o", "NAME,TYPE,SIZE,FSTYPE,MOUNTPOINTS", disk]]
    partitions = []
    for line in _bounded(["lsblk", "-rnpo", "PATH,TYPE", disk]).stdout.splitlines():
        path, _, kind = line.partition(" ")
        if kind == "part":
            partitions.append(path)
    # A partition path archinstall wrote after the kernel dropped it is a regular
    # file, which lsblk never lists, so look at what is in /dev as well.
    nodes = sorted(set(partitions) | {str(p) for p in Path(disk).parent.glob(f"{Path(disk).name}?*")})
    commands += [["stat", "-c", "%n: %F", node] for node in nodes]
    for path in partitions:
        commands += [
            ["ls", f"/sys/class/block/{Path(path).name}/holders"],
            ["wipefs", "--no-act", path],
        ]
    commands.append(["sh", "-c", "dmesg | tail -n 40"])
    lines = [f"› disk state after the failure on {disk}"]
    for cmd in commands:
        result = _bounded(cmd)
        lines.append(f"$ {' '.join(cmd)}")
        lines += [f"  {out}" for out in (result.stdout + result.stderr).splitlines()]
    info("\n    ".join(lines))


@contextmanager
def open_installer(
    arch_config: ArchConfig,
    mountpoint: Path,
    silent: bool = True,
) -> Iterator[Installer]:
    """Yield an open Installer; ensures __exit__ runs even on exception so
    /mnt is left clean for a retry."""
    if not arch_config.disk_config:
        raise RuntimeError("disk_config missing from arch config")
    with OmarchyInstaller(
        mountpoint,
        arch_config.disk_config,
        kernels=arch_config.kernels,
        silent=silent,
    ) as installer:
        yield installer


def target_missing_packages(target: Path, names: Iterable[str]) -> list[str]:
    """The names nothing installed in the target satisfies, in the order
    given: neither a package of that name nor one that provides it, as
    pacman -T answers against the target's own database. A package list
    names what a default set needs, and the image can carry a package that
    provides it under another name (dotnet-runtime-bin for dotnet-runtime on
    aarch64), which installing the name again only reports as up to date.

    One pacman run for the whole list. A target with no local database has
    nothing installed; pacman is not asked there, as it would create one."""
    names = list(names)
    dbpath = target / "var" / "lib" / "pacman"
    if not names or not (dbpath / "local").is_dir():
        return names
    result = capture(["pacman", "-T", "--root", str(target), "--dbpath", str(dbpath), *names])
    # 0 when every name is satisfied, 127 with the unsatisfied ones on stdout.
    if result.returncode not in (0, 127):
        raise RuntimeError(f"pacman -T could not read {dbpath}: {result.stderr.strip()}")
    unsatisfied = set(result.stdout.splitlines())
    return [name for name in names if name in unsatisfied]


def target_has_package(target: Path, name: str) -> bool:
    """Whether a package in the target is `name` or provides it."""
    return not target_missing_packages(target, [name])


def target_package_names(target: Path) -> set[str]:
    """The names of the packages installed in the target, and not what they
    provide: for checking that the image carries the very packages this ISO
    names (omarchy-dev provides omarchy, but a stable ISO's image must not
    hold it). Each local database entry is name-pkgver-pkgrel, and neither
    pkgver nor pkgrel may contain a hyphen, so the name is what is left of
    the last two."""
    local_db = target / "var" / "lib" / "pacman" / "local"
    if not local_db.is_dir():
        return set()
    return {entry.name.rsplit("-", 2)[0] for entry in local_db.iterdir() if (entry / "desc").is_file()}


def install_base_delta(
    installer: Installer,
    arch_config: ArchConfig,
    *,
    hostname: str | None,
    locale_config,
) -> None:
    """Installer.minimal_installation for a target that already holds the root
    image: everything it does around its base pacstrap, with the pacstrap
    reduced to the base packages the image does not carry (the kernel and the
    CPU microcode).

    Mirrors archinstall 4.4's and 4.5's minimal_installation step for step so the target
    ends up as that call would leave it: filesystem/encryption preparation
    (which also decides the mkinitcpio hooks), microcode detection, pacman.conf
    handling, vconsole, hostname, locale, and the helper flags later Installer
    methods look at. LVM layouts are not supported by the image path."""
    disk_config = installer._disk_config
    if disk_config.lvm_config:
        raise RuntimeError("root image install does not support LVM layouts")

    # Each framework call below has its own [step] timer: the function takes
    # 0.8 s with no package to install, and the timers show where.
    from .phases_impl import _time_step

    with _time_step("DELTA.prepare_fs_and_encrypt"):
        for mod in disk_config.device_modifications:
            for part in mod.partitions:
                if part.fs_type is None:
                    continue
                # 4.5 dropped the mountpoint, which 4.4 took and never used.
                if _method_accepts(installer._prepare_fs_type, "mountpoint"):
                    installer._prepare_fs_type(part.fs_type, part.mountpoint)
                else:
                    installer._prepare_fs_type(part.fs_type)
                if part in installer._disk_encryption.partitions:
                    installer._prepare_encrypt()

    with _time_step("DELTA.microcode"):
        if ucode := installer._get_microcode():
            (installer.target / "boot" / ucode).unlink(missing_ok=True)
            installer._base_packages.append(ucode.stem)

    with _time_step("DELTA.pacman_conf"):
        mirror_config = arch_config.mirror_config
        pacman_conf = PacmanConfig(installer.target)
        pacman_conf.enable(mirror_config.optional_repositories if mirror_config else [])
        pacman_conf.apply()

    with _time_step("DELTA.vconsole"):
        if locale_config and locale_config.kb_layout:
            installer.set_vconsole(locale_config)

    with _time_step("DELTA.package_delta"):
        # A --thor image ships linux-firmware's splits without linux-firmware-nvidia
        # and no linux-firmware meta package, while archinstall's base list still
        # names the meta. Its build declares the split list at this path; only then
        # stand the splits in for the meta and install any missing ones by name.
        # Plain images keep the upstream behaviour. Only a Jetson AGX Thor target
        # has raytone-thor-firmware, which owns nvidia/tegra264/vic.bin and
        # conflicts with linux-firmware-nvidia; every other board installed from
        # the image keeps that package, the NVIDIA firmware the meta brought.
        base_packages = list(installer._base_packages)
        if (
            "linux-firmware" in base_packages
            and target_missing_packages(installer.target, ["linux-firmware"])
            and FIRMWARE_SPLITS_FILE.is_file()
        ):
            firmware_splits = []
            for line in FIRMWARE_SPLITS_FILE.read_text().splitlines():
                line = line.strip()
                if line and not line.startswith("#"):
                    firmware_splits.append(line)
            if hw_platform() != "aarch64-thor" and "linux-firmware-nvidia" not in firmware_splits:
                firmware_splits.append("linux-firmware-nvidia")
            missing_firmware = target_missing_packages(installer.target, firmware_splits)
            base_packages = [
                pkg for pkg in base_packages if pkg != "linux-firmware"
            ] + missing_firmware
        delta = target_missing_packages(installer.target, base_packages)
        if delta:
            installer.pacman.strap(delta)
        installer._helper_flags["base-strapped"] = True

    with _time_step("DELTA.pacman_conf_persist"):
        pacman_conf.persist()
        if arch_config.pacman_config:
            pacman_conf.configure(arch_config.pacman_config)

    with _time_step("DELTA.fstrim"):
        if not installer._disable_fstrim:
            installer.enable_periodic_trim()

    with _time_step("DELTA.hostname"):
        if hostname:
            installer.set_hostname(hostname)

    with _time_step("DELTA.locale_and_keyboard"):
        if locale_config:
            if not _write_locale_conf_for_prebuilt(installer, locale_config):
                installer.set_locale(locale_config)
            if locale_config.kb_layout:
                installer.set_keyboard_language(locale_config.kb_layout)

    installer._helper_flags["base"] = True

    with _time_step("DELTA.post_base_install"):
        for function in installer.post_base_install:
            function(installer)
        # 4.5: services queued before the base existed (copy_iso_network_config).
        if services := getattr(installer, "_post_base_install_services", None):
            installer.enable_service(services)


def setup_zram_swap(installer: Installer) -> None:
    """Installer.setup_swap without its pacman.strap('zram-generator'): the
    root image carries the package. Enables the zram unit and records that
    zram is on, as archinstall 4.4 does. Its /etc zram-generator.conf is not
    reproduced: omarchy-settings ships the tuning as a vendor drop-in and the
    orchestrator removed archinstall's copy anyway."""
    if not target_has_package(installer.target, "zram-generator"):
        installer.pacman.strap("zram-generator")
    installer.enable_service("systemd-zram-setup@zram0.service")
    installer._zram_enabled = True


def is_pre_mount(arch_config: ArchConfig) -> bool:
    return bool(
        arch_config.disk_config
        and arch_config.disk_config.config_type == DiskLayoutType.Pre_mount
    )


def bootloader_enabled(arch_config: ArchConfig) -> bool:
    bl = arch_config.bootloader_config
    return bool(bl and bl.bootloader != Bootloader.NO_BOOTLOADER)


def is_limine(arch_config: ArchConfig) -> bool:
    bl = arch_config.bootloader_config
    return bool(bl and bl.bootloader == Bootloader.Limine)


def has_uefi() -> bool:
    return SysInfo.has_uefi()


def parent_device_path(dev_path: Path) -> Path:
    return get_parent_device_path(dev_path)


def unique_device_path(dev_path: Path) -> Path | None:
    return get_unique_path_for_device(dev_path)


def _application_handler():
    """Return archinstall's application handler across archinstall versions."""
    module = importlib.import_module("archinstall.lib.applications.application_handler")
    handler = getattr(module, "application_handler", None)
    if handler is not None and callable(getattr(handler, "install_applications", None)):
        return handler

    handler_class = getattr(module, "ApplicationHandler", None)
    if handler_class is None:
        raise RuntimeError("archinstall application handler is unavailable")
    try:
        handler = handler_class()
    except TypeError as exc:
        raise RuntimeError("archinstall ApplicationHandler cannot be constructed") from exc
    if not callable(getattr(handler, "install_applications", None)):
        raise RuntimeError("archinstall ApplicationHandler has no install_applications method")
    return handler


def _method_accepts(method, name: str) -> bool:
    """Return whether a bound archinstall method accepts a named argument.

    Do not use inspect.signature here: Python 3.14 may evaluate archinstall's
    lazy annotations, and some archinstall releases annotate with names that are
    only imported under TYPE_CHECKING.
    """
    fn = getattr(method, "__func__", method)
    code = getattr(fn, "__code__", None)
    if code is None:
        return True

    positional = code.co_varnames[:code.co_argcount]
    kwonly = code.co_varnames[code.co_argcount:code.co_argcount + code.co_kwonlyargcount]
    return name in (*positional, *kwonly)


def sanity_check(installer) -> None:
    """Archinstall 4.5 removed offline; retain it for older releases."""
    options = {"skip_ntp": True, "skip_wkd": True}
    if _method_accepts(installer.sanity_check, "offline"):
        options["offline"] = True
    installer.sanity_check(**options)


def _method_accepts_users(method) -> bool:
    return _method_accepts(method, "users")


def install_applications(
    installer: Installer,
    arch_config: ArchConfig,
    *,
    before_strap: Callable[[], None] | None = None,
    skip_packages: Iterable[str] = (),
) -> None:
    """Install archinstall application selections such as PipeWire audio.

    The configurator still writes archinstall's audio_config. We own phase
    ordering now, but should not silently drop archinstall's hardware-aware
    application installers (SOF/ALSA firmware detection, PipeWire packages,
    Bluetooth selections, etc.).
    """
    app_config = arch_config.app_config
    if not app_config:
        return

    users = arch_config.auth_config.users if arch_config.auth_config else None
    handler = _application_handler()
    install_applications_method = handler.install_applications
    skipped = set(skip_packages)

    # The application installers strap their package sets unconditionally.
    # The root image already carries those (PipeWire and friends) and the
    # offline mirror no longer does, and pacstrap --needed still has to
    # resolve every target before it can skip it. Strap only what the target
    # lacks (the hardware-detected firmware), minus any packages deferred to
    # Omarchy's own hardware setup, through the installer instance the handlers
    # call into.
    original_strap = installer.add_additional_packages

    def strap_missing(packages: str | list[str]) -> None:
        if isinstance(packages, str):
            packages = [packages]
        wanted = [pkg for pkg in packages if pkg not in skipped]
        if not wanted:
            return
        missing = target_missing_packages(installer.target, wanted)
        if missing:
            if before_strap is not None:
                before_strap()
            original_strap(missing)

    installer.add_additional_packages = strap_missing  # type: ignore[method-assign]
    try:
        if _method_accepts_users(install_applications_method):
            install_applications_method(installer, app_config, users)
        else:
            install_applications_method(installer, app_config)
    finally:
        del installer.add_additional_packages


def root_user(arch_config: ArchConfig) -> User | None:
    auth = arch_config.auth_config
    if not auth or not auth.root_enc_password:
        return None
    return User("root", auth.root_enc_password, False)
