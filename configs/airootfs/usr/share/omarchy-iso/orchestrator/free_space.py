"""Free-space install execution in the orchestrator.

Unifies free-space installs with full-disk sequencing: the configurator writes
only a declarative `omarchy_install.free_space_plan`, the orchestrator verifies
the install medium and validates the plan before touching the disk, then
creates the two new partitions, formats, sets up in-process deferred LUKS2,
mounts the btrfs subvolumes and ESP, and rolls back ONLY the partitions it
created if anything fails.
"""

from __future__ import annotations

import hashlib
import json
import os
import platform
from pathlib import Path
import re
import shlex
import stat
import subprocess
import tempfile
import time

from . import disk_udev
from .command import capture
from .luks_calibration import format_and_open_luks
from .ui import info

BOOT_MEDIUM_MOUNT = Path("/run/archiso/bootmnt")
MIN_PARTITION_BYTES = 1024 * 1024
SIZE_TOLERANCE_BYTES = 1024 * 1024
WAIT_DEVICE_TIMEOUT = 10.0
WAIT_DEVICE_INTERVAL = 0.2

_SFDISK_PART_RE = re.compile(r"^(\S+)\s*:\s*start=\s*(\d+),\s*size=\s*(\d+)\b")

ESP_TYPE = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
XBOOTLDR_TYPE = "bc13c2ff-59e6-4262-a352-b275fd6f7172"
# Beside Windows, systemd-boot starts from Windows' ESP, mounted here, and the
# partition the install made holds the boot images at /boot as an XBOOTLDR
# partition (omarchy-boot-partitions in the runtime).
WINDOWS_ESP_MOUNT = "/efi"
WINDOWS_BOOT_MANAGER = "EFI/Microsoft/Boot/bootmgfw.efi"
# systemd-boot (about 150 KB) and loader.conf, with room for FAT's clusters and
# the random seed systemd-boot keeps beside them.
WINDOWS_ESP_MIN_FREE = 1024 * 1024
# Where omarchy-boot-switch install writes on Windows' ESP. An ESP that has
# either already belongs to another systemd-boot, and is declined.
WINDOWS_ESP_OURS = ("EFI/systemd", "loader")


def install_writes_on_esp() -> tuple[str, ...]:
    """Every file omarchy-boot-switch install leaves on the ESP beside an
    XBOOTLDR partition (install_loader, then omarchy-boot-sync's loader.conf
    edits, which stage beside it and rename): systemd-boot and loader.conf."""
    arch = "aa64" if platform.machine() == "aarch64" else "x64"
    return (f"EFI/systemd/systemd-boot{arch}.efi", "loader/loader.conf")


# What those writes stage beside their file and rename over it, left behind
# only when one fails: omarchy-boot-sync's mktemp "$conf.XXXXXX" for
# loader.conf, and install_esp_file's "$dst.new" for the signed loader.
INSTALL_STAGING = re.compile(r"loader/loader\.conf\.[A-Za-z0-9]{6}|EFI/systemd/systemd-boot(?:x64|aa64)\.efi\.new")


def free_space_plan(ctx) -> dict | None:
    """Return the declarative free_space_plan dict when present, else None."""
    omarchy_install = getattr(ctx, "omarchy_install", None)
    if not isinstance(omarchy_install, dict):
        return None
    plan = omarchy_install.get("free_space_plan")
    return plan if isinstance(plan, dict) else None


def partition_path(disk: str, part_num: int) -> str:
    """Partition device path for `disk` and `part_num`, handling NVMe/mmcblk/loop pN."""
    if "nvme" in disk or "mmcblk" in disk or (disk and disk[-1].isdigit()):
        return f"{disk}p{part_num}"
    return f"{disk}{part_num}"


def _is_block_device(path: str | Path) -> bool:
    try:
        return stat.S_ISBLK(Path(path).stat().st_mode)
    except OSError:
        return False


def _block_device_size(disk: str) -> int:
    fd = os.open(disk, os.O_RDONLY | os.O_CLOEXEC)
    try:
        return os.lseek(fd, 0, os.SEEK_END)
    finally:
        os.close(fd)


def _boot_medium_disk() -> Path | None:
    """Whole block device backing /run/archiso/bootmnt, if mounted from a block device."""
    res = capture(["findmnt", "-no", "SOURCE", str(BOOT_MEDIUM_MOUNT)])
    source = res.stdout.strip() if res.returncode == 0 else ""
    if not source.startswith("/dev/"):
        return None
    pk = capture(["lsblk", "-no", "PKNAME", source])
    pkname = pk.stdout.strip().splitlines()[0].strip() if pk.returncode == 0 and pk.stdout.strip() else ""
    candidate = Path("/dev") / pkname if pkname else Path(source)
    try:
        return candidate.resolve(strict=True)
    except OSError:
        return None


def _parse_sfdisk_dump(disk: str, output: str) -> tuple[str, list[tuple[int, int, int]]]:
    """Parse `sfdisk -d` output into (label, [(part_num, start_bytes, size_bytes), ...])."""
    label = ""
    sector_size = 512
    partitions: list[tuple[int, int, int]] = []
    for raw_line in output.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if line.startswith("label:"):
            label = line.split(":", 1)[1].strip().lower()
            continue
        if line.startswith("sector-size:"):
            val = line.split(":", 1)[1].strip()
            if val.isdigit() and int(val) > 0:
                sector_size = int(val)
            continue
        match = _SFDISK_PART_RE.match(line)
        if not match:
            continue
        node, start_s, size_s = match.group(1), int(match.group(2)), int(match.group(3))
        if size_s == 0:
            continue
        if not node.startswith(disk):
            continue
        suffix = node[len(disk):]
        if suffix.startswith("p"):
            suffix = suffix[1:]
        if not suffix.isdigit():
            continue
        partitions.append((int(suffix), start_s * sector_size, size_s * sector_size))
    return label, partitions


def _read_partition_table(disk: str) -> tuple[str, list[tuple[int, int, int]]]:
    """Read the on-disk partition table using O_RDONLY `sfdisk -d` (0 udev events)."""
    result = subprocess.run(
        ["sfdisk", "-d", disk],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout or f"exit {result.returncode}").strip()
        raise RuntimeError(f"could not read partition table on {disk}: {detail}")
    return _parse_sfdisk_dump(disk, result.stdout)


def _require_strict_int(plan: dict, key: str) -> int:
    value = plan.get(key)
    if type(value) is not int:
        raise RuntimeError(f"free_space_plan.{key} must be an integer, got {value!r}")
    return value


def _require_strict_bool(plan: dict, key: str) -> bool:
    value = plan.get(key)
    if type(value) is not bool:
        raise RuntimeError(f"free_space_plan.{key} must be a boolean, got {value!r}")
    return value


def validate_free_space_plan(ctx) -> Path:
    """Validate `omarchy_install.free_space_plan` before touching the disk.

    Returns the canonical resolved block device Path for `disk`.
    """
    plan = free_space_plan(ctx)
    if plan is None:
        raise RuntimeError("free_space_plan missing")

    raw_disk = plan.get("disk")
    if not isinstance(raw_disk, str) or not raw_disk:
        raise RuntimeError("free_space_plan.disk missing")
    try:
        resolved = Path(raw_disk).resolve(strict=True)
    except OSError as exc:
        raise RuntimeError(f"free_space_plan.disk does not exist: {raw_disk}") from exc
    if not _is_block_device(resolved):
        raise RuntimeError(f"free_space_plan.disk is not a block device: {raw_disk} -> {resolved}")

    boot_disk = _boot_medium_disk()
    if boot_disk is not None and resolved == boot_disk:
        raise RuntimeError(f"free_space_plan targets the boot medium disk: {resolved}")

    needs_mklabel = _require_strict_bool(plan, "needs_mklabel")
    efi_start = _require_strict_int(plan, "efi_start_b")
    efi_end = _require_strict_int(plan, "efi_end_b")
    root_start = _require_strict_int(plan, "root_start_b")
    root_end = _require_strict_int(plan, "root_end_b")

    disk_size = _block_device_size(str(resolved))
    if not (0 < efi_start < efi_end <= root_start < root_end <= disk_size):
        raise RuntimeError(
            f"free_space_plan byte ranges invalid for {resolved} ({disk_size}B): "
            f"efi=[{efi_start}, {efi_end}), root=[{root_start}, {root_end})"
        )
    if (efi_end - efi_start) < MIN_PARTITION_BYTES or (root_end - root_start) < MIN_PARTITION_BYTES:
        raise RuntimeError("free_space_plan partition size below minimum 1 MiB")

    if os.path.ismount(ctx.target):
        raise RuntimeError(f"free_space_plan target {ctx.target} is already mounted")

    if not needs_mklabel:
        label, existing = _read_partition_table(str(resolved))
        for p_num, p_start, p_size in existing:
            p_end = p_start + p_size
            for role, start_b, end_b in (("EFI", efi_start, efi_end), ("root", root_start, root_end)):
                if start_b < p_end and p_start < end_b:
                    raise RuntimeError(
                        f"free_space_plan {role} range [{start_b}, {end_b}) overlaps "
                        f"existing partition {p_num} [{p_start}, {p_end}) on {resolved}"
                    )
        if label in ("dos", "msdos") and len(existing) > 2:
            raise RuntimeError(
                f"MBR disk {resolved} already has {len(existing)} partitions; need 2 free slots"
            )
    else:
        probe = subprocess.run(
            ["sfdisk", "-d", str(resolved)],
            capture_output=True,
            text=True,
            check=False,
        )
        if probe.returncode == 0:
            _, existing = _parse_sfdisk_dump(str(resolved), probe.stdout)
            if existing:
                raise RuntimeError(
                    f"free_space_plan requested mklabel gpt on {resolved}, "
                    f"but {len(existing)} partition(s) already exist"
                )

    # Every install is encrypted, a free-space one too.
    password = (getattr(ctx, "user_credentials", None) or {}).get("encryption_password") or ""
    if not password:
        raise RuntimeError("free-space install needs encryption_password in user_credentials.json")

    return resolved


def settle_disk_devices(disk: str, timeout: float = 30.0):
    """Settle udev for `disk` without stranding on systemd-udevd's EVENT_LOCKED
    200 ms + 1 s retry timer.

    Delegates to the shared `disk_udev.settle_disk` watchdog, which probes with
    non-blocking O_RDONLY `flock(LOCK_EX | LOCK_NB)` and nudges via sysfs
    `uevent` `"change\\n"` when the disk is unlocked. Returns udevadm's result.
    """
    return disk_udev.settle_disk(
        disk,
        lambda: subprocess.run(
            ["udevadm", "settle", f"--timeout={int(timeout)}"],
            check=False,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        ),
    )


def wait_for_device(
    device: str,
    *,
    timeout: float = WAIT_DEVICE_TIMEOUT,
    interval: float = WAIT_DEVICE_INTERVAL,
) -> None:
    """Wait up to `timeout` seconds for block device node `device` to appear."""
    if _is_block_device(device):
        return
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        subprocess.run(
            ["udevadm", "settle", "--timeout=2"],
            check=False,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if _is_block_device(device):
            return
        remaining = deadline - time.monotonic()
        if remaining > 0:
            time.sleep(min(interval, remaining))
    if not _is_block_device(device):
        raise RuntimeError(f"block device {device} did not appear within {timeout:g}s")


def _create_partition(
    disk: str,
    start_b: int,
    end_b: int,
    fstype: str,
    name: str,
    created_parts: list[int],
) -> int:
    """Create one partition in `[start_b, end_b)` and discover its exact on-disk
    number via O_RDONLY `sfdisk -d` diffing. Immediately appends to `created_parts`
    for scoped rollback before verifying size."""
    label, before_rows = _read_partition_table(disk)
    before_nums = {row[0] for row in before_rows}

    mkpart_arg = name if (label == "gpt" and name) else "primary"
    # parted end is inclusive, so end_b - 1 yields exact size (end_b - start_b),
    # preserving 4096-byte alignment for LUKS2.
    result = subprocess.run(
        [
            "parted", "--script", disk, "mkpart",
            mkpart_arg, fstype, f"{start_b}B", f"{end_b - 1}B",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout or f"exit {result.returncode}").strip()
        raise RuntimeError(f"parted mkpart {name} on {disk} failed: {detail}")

    _, after_rows = _read_partition_table(disk)
    after_by_num = {row[0]: row[2] for row in after_rows}
    after_nums = set(after_by_num)
    if len(after_nums) != len(before_nums) + 1 or not before_nums.issubset(after_nums):
        raise RuntimeError(
            f"unexpected partition table change on {disk}: before={sorted(before_nums)} after={sorted(after_nums)}"
        )

    new_nums = after_nums - before_nums
    part_num = next(iter(new_nums))
    created_parts.append(part_num)

    actual_size = after_by_num[part_num]
    want_size = end_b - start_b
    if not (want_size - SIZE_TOLERANCE_BYTES <= actual_size <= want_size + SIZE_TOLERANCE_BYTES):
        raise RuntimeError(
            f"partition {part_num} on {disk} size {actual_size}B outside expected {want_size}B +/- 1 MiB"
        )
    return part_num


def _run_disk_cmd(cmd: list[str], desc: str) -> None:
    """Run a disk command; on failure, log its output and raise with detail."""
    res = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if res.returncode != 0:
        combined = "\n".join(
            line for part in (res.stdout, res.stderr) for line in (part or "").splitlines() if line.strip()
        )
        if combined:
            for line in combined.splitlines():
                info(f"  {line}")
            raise RuntimeError(f"{desc} failed (exit {res.returncode}): {combined.splitlines()[-1]}")
        raise RuntimeError(f"{desc} failed (exit {res.returncode})")


def execute_free_space_plan(ctx) -> None:
    """Execute `omarchy_install.free_space_plan`: partition, settle, wipefs,
    in-process deferred LUKS2, mkfs.btrfs -K + subvolumes + mounts,
    mkfs.fat + typed mount -t vfat, populate storage intent, and verify."""
    from .phases_impl import (
        _boot_intent,
        _time_step,
        verify_pre_mounted_root_empty,
        verify_protected_mounts,
    )

    resolved = validate_free_space_plan(ctx)
    disk = str(resolved)
    plan = free_space_plan(ctx)
    assert plan is not None

    needs_mklabel = plan["needs_mklabel"]
    efi_start = plan["efi_start_b"]
    efi_end = plan["efi_end_b"]
    root_start = plan["root_start_b"]
    root_end = plan["root_end_b"]
    esp_mount = _boot_intent(ctx)["esp_mount"]

    created_state: dict[str, object] = {"disk": disk, "parts": []}
    ctx.state["free_space_created_parts"] = created_state
    created_parts: list[int] = created_state["parts"]  # type: ignore[assignment]

    with _time_step("FS.free_space_partition"):
        if needs_mklabel:
            _run_disk_cmd(["parted", "--script", disk, "mklabel", "gpt"], f"initializing GPT on {disk}")
        efi_num = _create_partition(disk, efi_start, efi_end, "fat32", "OMARCHY_EFI", created_parts)
        root_num = _create_partition(disk, root_start, root_end, "btrfs", "OMARCHY_ROOT", created_parts)
        _run_disk_cmd(
            ["parted", "--script", disk, "set", str(efi_num), "esp", "on"],
            f"flagging partition {efi_num} as ESP on {disk}",
        )
        ctx.state["free_space_efi_part"] = efi_num
        efi_dev = partition_path(disk, efi_num)
        root_dev = partition_path(disk, root_num)
        if not (_is_block_device(efi_dev) and _is_block_device(root_dev)):
            subprocess.run(["partprobe", disk], check=False, capture_output=True, text=True)

    with _time_step("FS.free_space_settle"):
        settle_disk_devices(disk)
        wait_for_device(efi_dev)
        wait_for_device(root_dev)

    with _time_step("FS.free_space_wipefs"):
        _run_disk_cmd(["wipefs", "-af", efi_dev], f"clearing stale signatures on {efi_dev}")
        _run_disk_cmd(["wipefs", "-af", root_dev], f"clearing stale signatures on {root_dev}")

    with _time_step("FS.free_space_luks"):
        passphrase = (ctx.user_credentials.get("encryption_password") or "").encode("utf-8")
        deferred = format_and_open_luks(
            root_dev,
            "omarchy_root",
            passphrase,
            staged_keyslot=bool(getattr(ctx, "defer_provisioning", False)),
        )
        if deferred is not None:
            ctx.state.setdefault("luks_deferred_keyslots", []).append(deferred)
        root_mapper = "/dev/mapper/omarchy_root"
        luks_uuid = capture(["blkid", "-p", "-s", "UUID", "-o", "value", root_dev]).stdout.strip()
        if not luks_uuid:
            raise RuntimeError(f"blkid -p returned no LUKS UUID for {root_dev}")

    with _time_step("FS.free_space_mkfs_and_mount"):
        # -K skips whole-device TRIM on this throwaway btrfs (the root image overwrites
        # it moments later, and stage_first_boot_trim trims free space on first boot).
        _run_disk_cmd(["mkfs.btrfs", "-K", "-f", "-L", "OMARCHY", root_mapper], f"creating Btrfs on {root_mapper}")
        wait_for_device(root_mapper)

        btrfs_root = ctx.target / "btrfs-root"
        btrfs_root.mkdir(parents=True, exist_ok=True)
        _run_disk_cmd(["mount", root_mapper, str(btrfs_root)], f"mounting {root_mapper}")
        try:
            for subvol in ("@", "@home", "@log", "@pkg"):
                _run_disk_cmd(
                    ["btrfs", "subvolume", "create", str(btrfs_root / subvol)],
                    f"creating subvolume {subvol}",
                )
        finally:
            subprocess.run(["umount", str(btrfs_root)], check=False, capture_output=True, text=True)
            try:
                btrfs_root.rmdir()
            except OSError:
                pass

        _run_disk_cmd(
            ["mount", "-o", "noatime,compress=zstd:1,subvol=@", root_mapper, str(ctx.target)],
            f"mounting target root {ctx.target}",
        )
        esp_target = ctx.target / esp_mount.lstrip("/")
        for rel in ("home", "var/log", "var/cache/pacman/pkg"):
            (ctx.target / rel).mkdir(parents=True, exist_ok=True)
        esp_target.mkdir(parents=True, exist_ok=True)

        for subvol, rel in (("@home", "home"), ("@log", "var/log"), ("@pkg", "var/cache/pacman/pkg")):
            _run_disk_cmd(
                ["mount", "-o", f"noatime,compress=zstd:1,subvol={subvol}", root_mapper, str(ctx.target / rel)],
                f"mounting /{rel}",
            )

        _run_disk_cmd(["mkfs.fat", "-F32", "-n", "OMARCHY_EFI", efi_dev], f"creating ESP filesystem on {efi_dev}")
        # Typed mount (-t vfat): avoids /proc/filesystems probing squashfs before udev finishes.
        _run_disk_cmd(["mount", "-t", "vfat", efi_dev, str(esp_target)], f"mounting ESP at {esp_target}")

    storage = ctx.omarchy_install.setdefault("storage", {})
    storage["esp_device"] = efi_dev
    storage["root_device"] = root_dev
    storage["root_mapper"] = root_mapper
    storage["luks_uuid"] = luks_uuid

    with _time_step("FS.free_space_verify"):
        verify_protected_mounts(ctx)
        verify_pre_mounted_root_empty(ctx, root_mapper)

    info(f"› free-space layout ready: esp={efi_dev} root={root_dev} mapper={root_mapper}")


def _disk_partitions(disk: str) -> list[dict]:
    """Every partition on `disk` as lsblk -P lists it: NAME, PARTTYPE, FSTYPE,
    PARTUUID (lower case), with "" for what it can't read."""
    listing = capture(["lsblk", "-npP", "-o", "NAME,TYPE,PARTTYPE,FSTYPE,PARTUUID", disk])
    parts = []
    for line in listing.stdout.splitlines():
        fields = dict(field.split("=", 1) for field in shlex.split(line) if "=" in field)
        if fields.get("TYPE") == "part":
            parts.append({key: fields.get(key, "").lower() if key != "NAME" else fields.get(key, "")
                          for key in ("NAME", "PARTTYPE", "FSTYPE", "PARTUUID")})
    return parts


def select_windows_esp(disk: str, windows_guids: set[str], exclude: str | None = None) -> tuple[str | None, str]:
    """The ESP on `disk` that a "Windows Boot Manager" boot entry starts
    \\EFI\\Microsoft\\Boot\\bootmgfw.efi from, by its GPT partition GUID, and
    why not where there is none to choose for certain: no such entry, none or
    several matching ESPs, or an XBOOTLDR partition already on the disk, which
    systemd-boot would read instead of Omarchy's."""
    parts = _disk_partitions(disk)
    if any(p["PARTTYPE"] == XBOOTLDR_TYPE for p in parts):
        return None, "the disk already has an XBOOTLDR partition, which systemd-boot would read instead"
    if not windows_guids:
        return None, "no Windows Boot Manager boot entry starts \\EFI\\Microsoft\\Boot\\bootmgfw.efi from a GPT partition"
    matches = [p["NAME"] for p in parts
               if p["NAME"] != exclude and p["PARTTYPE"] == ESP_TYPE and p["FSTYPE"] == "vfat"
               and p["PARTUUID"] in windows_guids]
    if len(matches) != 1:
        return None, ("no ESP on this disk is the one Windows Boot Manager starts from" if not matches
                      else f"Windows Boot Manager's entries name {len(matches)} ESPs on this disk")
    return matches[0], ""


def _esp_manifest(esp: Path) -> dict:
    """Every file on `esp` with its SHA-256, and every directory, relative."""
    files, dirs = {}, []
    for path in sorted(esp.rglob("*")):
        rel = path.relative_to(esp).as_posix()
        if path.is_dir():
            dirs.append(rel)
        elif path.is_file():
            files[rel] = hashlib.sha256(path.read_bytes()).hexdigest()
    return {"files": files, "dirs": dirs}


def _partition_row(disk: str, part: int) -> tuple[int, int] | None:
    _, rows = _read_partition_table(disk)
    return next(((start, size) for num, start, size in rows if num == part), None)


def _set_partition_type(disk: str, part: int, device: str, parttype: str) -> bool:
    """Set partition `part`'s GPT type and check it took: read back from the
    disk, and as udev now reports it for lsblk and the boot tooling."""
    if subprocess.run(["sfdisk", "--no-reread", "--no-tell-kernel", "--part-type", disk, str(part), parttype],
                      capture_output=True, text=True, check=False).returncode != 0:
        return False
    written = capture(["sfdisk", "--part-type", disk, str(part)]).stdout.strip().lower()
    triggered = subprocess.run(["udevadm", "trigger", "--action=change", device],
                               capture_output=True, check=False).returncode == 0
    settled = getattr(settle_disk_devices(disk), "returncode", 1) == 0
    seen = capture(["lsblk", "-dno", "PARTTYPE", device]).stdout.strip().lower()
    return written == parttype and triggered and settled and seen == parttype


def _retype_boot_partition(disk: str, part: int, device: str, mountpoint: Path) -> bool:
    """Make the install's new EFI partition an XBOOTLDR partition, unmounted
    while it changes, its geometry and type checked after. Where that doesn't
    hold, it gets the EFI type back, checked the same way, and False says the
    install keeps it as its ESP; an EFI type that won't come back stops the
    install."""
    before = _partition_row(disk, part)
    if before is None or subprocess.run(["umount", str(mountpoint)], capture_output=True, check=False).returncode != 0:
        return False
    retyped = _set_partition_type(disk, part, device, XBOOTLDR_TYPE) and _partition_row(disk, part) == before
    if not retyped:
        if not (_set_partition_type(disk, part, device, ESP_TYPE) and _partition_row(disk, part) == before):
            raise RuntimeError(f"{device} could not be made an XBOOTLDR partition, and its EFI type would not come back")
        info(f"› could not make {device} an XBOOTLDR partition; Omarchy keeps an EFI partition of its own")
    _run_disk_cmd(["mount", "-t", "vfat", device, str(mountpoint)], f"mounting {device} at {mountpoint}")
    return retyped


def boot_beside_windows(ctx, windows_guids: set[str]) -> str | None:
    """Turn the free-space install's new EFI partition into an XBOOTLDR
    partition beside the ESP Windows Boot Manager's boot entry names on the
    same disk, and mount that ESP read-only at WINDOWS_ESP_MOUNT, where
    systemd-boot and loader.conf go and nothing else. Windows keeps booting
    from its own ESP. Everything is checked before anything changes; where any
    of it doesn't hold, this declines, returning None, and the install keeps
    the EFI partition it made, as before. Returns Windows' ESP."""
    plan = free_space_plan(ctx)
    storage = ctx.omarchy_install.setdefault("storage", {})
    boot = ctx.omarchy_install.setdefault("boot", {})
    own, part = storage.get("esp_device"), ctx.state.get("free_space_efi_part")
    if plan is None or not own or part is None:
        return None
    disk = str(Path(plan["disk"]).resolve())
    if _read_partition_table(disk)[0] != "gpt":
        return None
    windows_esp, reason = select_windows_esp(disk, windows_guids, exclude=own)
    if windows_esp is None:
        info(f"› Omarchy keeps an EFI partition of its own: {reason}")
        return None

    # Read-only until the install writes: what is there, and whether it fits.
    mountpoint = ctx.target / WINDOWS_ESP_MOUNT.lstrip("/")
    mountpoint.mkdir(parents=True, exist_ok=True)
    if subprocess.run(["mount", "-t", "vfat", "-o", "ro", windows_esp, str(mountpoint)],
                      capture_output=True, check=False).returncode != 0:
        info(f"› Windows' ESP {windows_esp} would not mount; Omarchy keeps an EFI partition of its own")
        return None
    fs_stat = os.statvfs(mountpoint)
    free = fs_stat.f_bavail * fs_stat.f_frsize
    declined = ""
    if not (mountpoint / WINDOWS_BOOT_MANAGER).is_file():
        declined = f"Windows' ESP {windows_esp} has no {WINDOWS_BOOT_MANAGER}"
    elif any((mountpoint / rel).exists() for rel in WINDOWS_ESP_OURS):
        declined = f"Windows' ESP {windows_esp} already has another systemd-boot on it"
    elif free < WINDOWS_ESP_MIN_FREE:
        declined = f"Windows' ESP {windows_esp} has {free // 1024} KB free, too little for systemd-boot"
    manifest = None if declined else _esp_manifest(mountpoint)
    boot_mount = ctx.target / (boot.get("esp_mount") or "/boot").lstrip("/")
    if declined or not _retype_boot_partition(disk, part, own, boot_mount):
        subprocess.run(["umount", str(mountpoint)], capture_output=True, check=False)
        if declined:
            info(f"› Omarchy keeps an EFI partition of its own: {declined}")
        return None

    boot["xbootldr_mount"] = boot.get("esp_mount") or "/boot"
    boot["esp_mount"] = WINDOWS_ESP_MOUNT
    # Windows' fallback loader stays Windows'.
    boot["enable_fallback"] = False
    storage["xbootldr_device"] = own
    storage["esp_device"] = windows_esp
    ctx.state["windows_esp"] = windows_esp
    partuuid = capture(["lsblk", "-dno", "PARTUUID", windows_esp]).stdout.strip().lower()
    ctx.state["windows_esp_manifest"] = {"device": windows_esp, "partuuid": partuuid, "mount": str(mountpoint), **manifest}
    info(f"› beside Windows: systemd-boot on Windows' ESP {windows_esp} at {WINDOWS_ESP_MOUNT}, "
         f"boot images on {own} (XBOOTLDR) at {boot['xbootldr_mount']}")
    return windows_esp


def _mounted_windows_esp(saved: dict) -> bool:
    """Whether what is mounted at Windows' ESP's mountpoint is still that ESP,
    by GPT partition GUID."""
    source = capture(["findmnt", "-no", "SOURCE", saved["mount"]]).stdout.strip()
    mounted = capture(["lsblk", "-dno", "PARTUUID", source]).stdout.strip().lower() if source else ""
    return bool(mounted) and mounted == saved["partuuid"]


def start_windows_esp_publication(ctx) -> None:
    """Before omarchy-boot-switch install writes to Windows' ESP: check it is
    still that ESP and that nothing has appeared since where the install
    writes, which it would overwrite, arm the rollback, and only then mount it
    read-write."""
    saved = ctx.state["windows_esp_manifest"]
    if not _mounted_windows_esp(saved):
        raise RuntimeError(f"{saved['mount']} isn't Windows' ESP {saved['device']} any more")
    esp = Path(saved["mount"])
    if taken := [rel for rel in install_writes_on_esp() if (esp / rel).exists()]:
        raise RuntimeError(f"{', '.join(taken)} appeared on Windows' ESP, and the install won't write over it")
    ctx.state["windows_esp_publishing"] = {"written": None}
    _run_disk_cmd(["mount", "-o", "remount,rw", saved["mount"]], "remounting Windows' ESP read-write")


def finish_windows_esp_publication(ctx) -> None:
    """Once the install has written: record each file it wrote on Windows' ESP
    with its digest, and the directories it made, which are all a rollback may
    remove; sync, and mount it read-only again."""
    saved, publishing = ctx.state["windows_esp_manifest"], ctx.state["windows_esp_publishing"]
    esp = Path(saved["mount"])
    publishing["written"] = {rel: hashlib.sha256((esp / rel).read_bytes()).hexdigest()
                             for rel in install_writes_on_esp() if (esp / rel).is_file()}
    publishing["made"] = [rel for rel in WINDOWS_ESP_OURS if rel not in saved["dirs"] and (esp / rel).is_dir()]
    if subprocess.run(["sync", "-f", saved["mount"]], capture_output=True, check=False).returncode != 0:
        raise RuntimeError("syncing Windows' ESP failed")
    _run_disk_cmd(["mount", "-o", "remount,ro", saved["mount"]], "remounting Windows' ESP read-only")


def restore_windows_esp(ctx) -> None:
    """After a failed install, take off Windows' ESP the files the install
    wrote there, each only while it is still what was written, and the
    directories it made once they are empty. Nothing else is ever removed: a
    publication cut short, before what it wrote was recorded, removes only
    the staging leftovers below, and every other change since the ESP was first looked at is
    reported and left. The install's own staging leftovers, by the exact names
    the runtime stages under, go too where they weren't there before. Nothing
    else writes to Windows' ESP while a live ISO installs, so a file another
    writer swapped in between the checks and the install's write isn't guarded
    against. Until that and a sync succeed, the record of what was there
    stays, in a file it names."""
    state = getattr(ctx, "state", None)
    saved = state.get("windows_esp_manifest") if isinstance(state, dict) else None
    publishing = state.get("windows_esp_publishing") if isinstance(state, dict) else None
    if not saved or not publishing:
        return
    esp = Path(saved["mount"])
    problems = []
    written = publishing.get("written")
    leftovers = []
    identified = _mounted_windows_esp(saved)
    if not identified:
        problems.append(f"{esp} isn't Windows' ESP {saved['device']} any more")
    else:
        subprocess.run(["mount", "-o", "remount,rw", str(esp)], capture_output=True, check=False)
        leftovers = [rel for rel in _esp_manifest(esp)["files"]
                     if INSTALL_STAGING.fullmatch(rel) and rel not in saved["files"]]
        for rel in leftovers:
            try:
                (esp / rel).unlink()
            except OSError as exc:
                problems.append(f"could not remove {rel}: {exc}")
    if identified and written is None:
        problems += [f"{rel} may be the install's, cut short before it was recorded, so it stays"
                     for rel in install_writes_on_esp() if (esp / rel).exists()]
    elif identified:
        for rel, digest in written.items():
            path = esp / rel
            if not path.is_file():
                continue
            if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
                problems.append(f"{rel} changed since the install wrote it, so it stays")
                continue
            try:
                path.unlink()
            except OSError as exc:
                problems.append(f"could not remove {rel}: {exc}")
        for rel in publishing.get("made", []):
            try:
                if (esp / rel).is_dir():
                    (esp / rel).rmdir()
            except OSError:
                problems.append(f"{rel}/ holds something besides the install's files, so it stays")
    if identified:
        now = _esp_manifest(esp)
        problems += [f"{rel} changed, and was never Omarchy's to write" for rel, digest in saved["files"].items()
                     if now["files"].get(rel, digest) != digest]
        problems += [f"{rel} is missing" for rel in saved["files"] if rel not in now["files"]]
        problems += [f"{rel} appeared, and isn't the install's, so it stays" for rel in sorted(now["files"])
                     if rel not in saved["files"] and rel not in (written or {}) and rel not in leftovers]
        if subprocess.run(["sync", "-f", str(esp)], capture_output=True, check=False).returncode != 0:
            problems.append("sync failed")
    if problems:
        record = Path(tempfile.mkstemp(prefix="omarchy-windows-esp-", suffix=".json")[1])
        record.write_text(json.dumps({"before": saved, "publishing": publishing}, indent=1))
        for problem in problems:
            info(f"› Windows' ESP: {problem}")
        info(f"› what Windows' ESP held before the install is listed in {record}")
        return
    state.pop("windows_esp_publishing", None)
    info("› Windows' ESP is as it was")


def rollback_free_space_parts(ctx) -> None:
    """Idempotently delete ONLY the partitions created by `execute_free_space_plan`,
    highest number first, leaving all pre-existing OS partitions untouched."""
    state = getattr(ctx, "state", None)
    if not isinstance(state, dict):
        return
    created = state.get("free_space_created_parts")
    if not isinstance(created, dict):
        return
    parts = created.get("parts") or []
    disk = created.get("disk")
    if not disk or not parts:
        return
    for num in sorted({int(n) for n in parts}, reverse=True):
        subprocess.run(["parted", "--script", str(disk), "rm", str(num)], check=False, capture_output=True, text=True)
    subprocess.run(["partprobe", str(disk)], check=False, capture_output=True, text=True)
    settle_disk_devices(str(disk))
    parts.clear()
