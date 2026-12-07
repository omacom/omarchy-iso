"""Multi-disk Btrfs install execution in the orchestrator.

A full-disk install can span several disks: every selected disk gets its own
ESP and a LUKS2-encrypted root partition, and one Btrfs filesystem is made
across the encrypted partitions with a RAID profile (RAID0 by default). The
pre-built root image is written to the first encrypted partition, then the
other partitions join the filesystem with `btrfs device add` and a balance
converts the data, metadata and system chunks to the chosen profile.

The configurator writes only a declarative `omarchy_install.multi_disk_plan`;
this module validates it before any disk is touched and executes it into the
same pre-mounted target the free-space install uses. Everything after the
layout (root image, fstab, crypttab, cmdline, boot) is shared with that path.

Multi-disk installs are UEFI-only: each disk carries a FAT ESP for the
bootloader, and there is no BIOS boot partition in the layout.
"""

from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess

from .command import capture
from .luks_calibration import format_and_open_luks
from .ui import info
from . import free_space as fs

MIB = 1024 * 1024
GIB = 1024 * MIB
# The same first MiB for GPT and the 2 GiB ESP the full-disk layout uses.
FIRST_START_B = 1 * MIB
GPT_RESERVE_B = 1 * MIB
ESP_SIZE_B = 2 * GIB
# A disk must hold the ESP and a useful root share, and the filesystem as a
# whole must still fit Omarchy with room to grow.
MIN_DISK_B = 8 * GIB
MIN_TOTAL_ROOT_B = 32 * GIB

RAID_PROFILES = ("raid0", "raid1", "raid10", "single")
MIN_DEVICES = {"raid0": 2, "raid1": 2, "raid10": 4, "single": 1}

# The runtime grow command reads this: one ESP PARTUUID per line, the ESPs
# that mirror /boot. Kept outside fstab so the boot tooling still sees exactly
# one ESP.
BOOT_MIRRORS_CONF = Path("etc/omarchy/boot-mirrors.conf")

# The subvolumes mounted besides @, as the free-space install mounts them.
EXTRA_SUBVOLUMES = (("@home", "home"), ("@log", "var/log"), ("@pkg", "var/cache/pacman/pkg"))
BTRFS_OPTS = "noatime,compress=zstd:1"


def multi_disk_plan(ctx) -> dict | None:
    """Return the declarative multi_disk_plan dict when present, else None."""
    omarchy_install = getattr(ctx, "omarchy_install", None)
    if not isinstance(omarchy_install, dict):
        return None
    plan = omarchy_install.get("multi_disk_plan")
    return plan if isinstance(plan, dict) else None


def _require_strict_bool(plan: dict, key: str) -> bool:
    value = plan.get(key)
    if type(value) is not bool:
        raise RuntimeError(f"multi_disk_plan.{key} must be a boolean, got {value!r}")
    return value


def _require_strict_int(plan: dict, key: str) -> int:
    value = plan.get(key)
    if type(value) is not int:
        raise RuntimeError(f"multi_disk_plan.{key} must be an integer, got {value!r}")
    return value


def _require_disk_list(plan: dict) -> list[str]:
    value = plan.get("disks")
    if not isinstance(value, list) or not value or not all(isinstance(d, str) and d for d in value):
        raise RuntimeError(f"multi_disk_plan.disks must be a non-empty list of device paths, got {value!r}")
    return value


def disk_layout(disk_size_b: int, esp_size_b: int = ESP_SIZE_B) -> dict[str, int]:
    """Byte ranges for the ESP and root partitions of one disk: [start, end).

    The first MiB holds the GPT primary header and alignment, the last MiB the
    backup header, as in the single-disk full layout.
    """
    efi_start = FIRST_START_B
    efi_end = efi_start + esp_size_b
    root_start = (efi_end + MIB - 1) // MIB * MIB
    root_end = (disk_size_b - GPT_RESERVE_B) // MIB * MIB
    if root_end <= root_start:
        raise RuntimeError(
            f"disk of {disk_size_b} bytes has no room for a {esp_size_b}-byte ESP and a root partition"
        )
    return {
        "efi_start_b": efi_start,
        "efi_end_b": efi_end,
        "root_start_b": root_start,
        "root_end_b": root_end,
    }


def _mounted_children(disk: str) -> list[str]:
    """Partitions or holders on `disk` that something has mounted."""
    listing = capture(["lsblk", "-nrpo", "NAME,MOUNTPOINTS", disk])
    mounted = []
    for line in listing.stdout.splitlines():
        fields = line.split()
        if len(fields) > 1 and fields[0] != disk:
            mounted.append(" ".join(fields))
    return mounted


def validate_multi_disk_plan(ctx) -> list[Path]:
    """Validate `omarchy_install.multi_disk_plan` before touching any disk.

    Returns the canonical resolved block devices in the plan's order, the
    first one carrying the root image.
    """
    plan = multi_disk_plan(ctx)
    if plan is None:
        raise RuntimeError("multi_disk_plan missing")

    raw_disks = _require_disk_list(plan)
    profile = plan.get("raid_profile", "raid0")
    if profile not in RAID_PROFILES:
        raise RuntimeError(f"multi_disk_plan.raid_profile {profile!r} is not one of {', '.join(RAID_PROFILES)}")
    encrypt = _require_strict_bool(plan, "encrypt")
    if not encrypt:
        raise RuntimeError("multi_disk_plan.encrypt must be true: every Omarchy install is encrypted")
    _require_strict_bool(plan, "esp_mirror")
    esp_size = _require_strict_int(plan, "esp_size_b")
    if esp_size < 256 * MIB:
        raise RuntimeError(f"multi_disk_plan.esp_size_b {esp_size} is too small for a boot partition")

    resolved: list[Path] = []
    for raw in raw_disks:
        try:
            device = Path(raw).resolve(strict=True)
        except OSError as exc:
            raise RuntimeError(f"multi_disk_plan disk does not exist: {raw}") from exc
        if not fs._is_block_device(device):
            raise RuntimeError(f"multi_disk_plan disk is not a block device: {raw} -> {device}")
        if device in resolved:
            raise RuntimeError(f"multi_disk_plan names {device} twice")
        resolved.append(device)

    if len(resolved) < 2:
        raise RuntimeError("multi_disk_plan needs at least two disks")
    if len(resolved) < MIN_DEVICES[profile]:
        raise RuntimeError(
            f"multi_disk_plan RAID profile {profile} needs at least {MIN_DEVICES[profile]} disks, got {len(resolved)}"
        )

    boot_disk = fs._boot_medium_disk()
    total_root = 0
    for device in resolved:
        size = fs._block_device_size(str(device))
        if size < MIN_DISK_B:
            raise RuntimeError(f"multi_disk_plan disk {device} is {size} bytes, below the {MIN_DISK_B}-byte minimum")
        if boot_disk is not None and device == boot_disk:
            raise RuntimeError(f"multi_disk_plan targets the boot medium disk: {device}")
        mounted = _mounted_children(str(device))
        if mounted:
            raise RuntimeError(f"multi_disk_plan disk {device} has mounted partitions: {', '.join(mounted)}")
        layout = disk_layout(size, esp_size)
        total_root += layout["root_end_b"] - layout["root_start_b"]
    if total_root < MIN_TOTAL_ROOT_B:
        raise RuntimeError(
            f"multi_disk_plan offers {total_root} root bytes across the disks, below the "
            f"{MIN_TOTAL_ROOT_B}-byte minimum for Omarchy"
        )

    if os.path.ismount(ctx.target):
        raise RuntimeError(f"multi_disk_plan target {ctx.target} is already mounted")
    if not os.path.isdir("/sys/firmware/efi"):
        raise RuntimeError("multi_disk_plan needs UEFI: the layout boots from a FAT ESP on each disk")

    password = (getattr(ctx, "user_credentials", None) or {}).get("encryption_password") or ""
    if not password:
        raise RuntimeError("multi-disk install needs encryption_password in user_credentials.json")

    return resolved


def _install_disk_numbers(disk: str, efi_num: int, root_num: int) -> None:
    subprocess.run(
        ["parted", "--script", disk, "set", str(efi_num), "esp", "on"],
        check=True,
        capture_output=True,
        text=True,
    )
    info(f"› {disk}: ESP partition {efi_num}, root partition {root_num}")


def _mkfs_esp(device: str, index: int) -> None:
    # One ESP per disk: the labels are unique (11 characters is FAT's limit)
    # so nothing can mount the wrong one by label.
    label = f"OMARCHY_EF{index}"
    fs._run_disk_cmd(["mkfs.fat", "-F32", "-n", label, device], f"creating ESP filesystem on {device}")


def _wait_for_luks_uuid(device: str) -> str:
    uuid = capture(["blkid", "-p", "-s", "UUID", "-o", "value", device]).stdout.strip()
    if not uuid:
        raise RuntimeError(f"blkid -p returned no LUKS UUID for {device}")
    return uuid


def _mount(source: str, mountpoint: Path, *, options: list[str] | None = None, fstype: str | None = None) -> None:
    mountpoint.mkdir(parents=True, exist_ok=True)
    cmd = ["mount"]
    if options:
        cmd += ["-o", ",".join(options)]
    if fstype:
        cmd += ["-t", fstype]
    cmd += [source, str(mountpoint)]
    fs._run_disk_cmd(cmd, f"mounting {source} at {mountpoint}")


def execute_multi_disk_plan(ctx) -> None:
    """Execute `omarchy_install.multi_disk_plan`: partition every disk, make
    and open a LUKS2 volume per root partition, build one Btrfs across them,
    and record the @ layout the root image will be written onto and mounted
    from.

    The extra encrypted devices are handed to _place_root_image in
    ctx.state, which adds them to the filesystem and balances the chunks to
    the RAID profile after the image is written.
    """
    from .phases_impl import _boot_intent, _time_step

    disks = [str(device) for device in validate_multi_disk_plan(ctx)]
    plan = multi_disk_plan(ctx)
    assert plan is not None
    profile = plan.get("raid_profile", "raid0")
    esp_size = plan["esp_size_b"]
    esp_mirror = plan["esp_mirror"]
    esp_mount = _boot_intent(ctx)["esp_mount"]

    # What a failed run must undo: the partitions made here and the mappers
    # opened from them. Filled before each step so a failure part-way is
    # rolled back too.
    created: dict[str, object] = {"disks": {}, "mappers": []}
    ctx.state["multi_disk_created"] = created
    parts_by_disk: dict[str, list[int]] = created["disks"]  # type: ignore[assignment]
    mappers: list[str] = created["mappers"]  # type: ignore[assignment]

    layouts = {disk: disk_layout(fs._block_device_size(disk), esp_size) for disk in disks}

    with _time_step("FS.multi_disk_partition"):
        for index, disk in enumerate(disks):
            fs._run_disk_cmd(["parted", "--script", disk, "mklabel", "gpt"], f"initializing GPT on {disk}")
            parts_by_disk[disk] = []
            layout = layouts[disk]
            efi_num = fs._create_partition(
                disk, layout["efi_start_b"], layout["efi_end_b"], "fat32", f"OMARCHY_EFI{index}", parts_by_disk[disk]
            )
            root_num = fs._create_partition(
                disk, layout["root_start_b"], layout["root_end_b"], "btrfs", f"OMARCHY_ROOT{index}", parts_by_disk[disk]
            )
            _install_disk_numbers(disk, efi_num, root_num)

    efi_devs = [fs.partition_path(disk, parts_by_disk[disk][0]) for disk in disks]
    root_devs = [fs.partition_path(disk, parts_by_disk[disk][1]) for disk in disks]

    with _time_step("FS.multi_disk_settle"):
        for disk in disks:
            fs.settle_disk_devices(disk)
        for device in efi_devs + root_devs:
            fs.wait_for_device(device)

    with _time_step("FS.multi_disk_wipefs"):
        for device in efi_devs + root_devs:
            fs._run_disk_cmd(["wipefs", "-af", device], f"clearing stale signatures on {device}")

    with _time_step("FS.multi_disk_mkfs_esp"):
        # Every selected disk carries an ESP; only the first is mounted during
        # the install, the others are mirrored at the end.
        for index, device in enumerate(efi_devs):
            _mkfs_esp(device, index)

    with _time_step("FS.multi_disk_luks"):
        passphrase = (ctx.user_credentials.get("encryption_password") or "").encode("utf-8")
        luks_uuids: list[str] = []
        for index, root_dev in enumerate(root_devs):
            mapper = f"omarchy_root{index}"
            deferred = format_and_open_luks(
                root_dev,
                mapper,
                passphrase,
                staged_keyslot=bool(getattr(ctx, "defer_provisioning", False)),
            )
            if deferred is not None:
                ctx.state.setdefault("luks_deferred_keyslots", []).append(deferred)
            mappers.append(mapper)
            luks_uuids.append(_wait_for_luks_uuid(root_dev))

    mapper_devs = [f"/dev/mapper/{name}" for name in mappers]
    with _time_step("FS.multi_disk_settle_mappers"):
        for device in mapper_devs:
            fs.wait_for_device(device)

    with _time_step("FS.multi_disk_mkfs_btrfs"):
        fs._run_disk_cmd(["mkfs.btrfs", "-K", "-f", "-L", "OMARCHY", mapper_devs[0]], f"creating Btrfs on {mapper_devs[0]}")

    btrfs_root = ctx.target / "btrfs-root"
    btrfs_root.mkdir(parents=True, exist_ok=True)
    try:
        _mount(mapper_devs[0], btrfs_root)
        with _time_step("FS.multi_disk_subvolumes"):
            for subvol in ("@", *(name for name, _ in EXTRA_SUBVOLUMES)):
                fs._run_disk_cmd(
                    ["btrfs", "subvolume", "create", str(btrfs_root / subvol)],
                    f"creating subvolume {subvol}",
                )
    finally:
        subprocess.run(["umount", str(btrfs_root)], check=False, capture_output=True)
        try:
            btrfs_root.rmdir()
        except OSError:
            pass

    # The root image is written over the first encrypted partition while
    # nothing is mounted on it (see _place_root_image); this is the mount
    # table it replays afterwards.
    ctx.state["root_image_target"] = (
        [
            {"target": str(ctx.target), "source": f"{mapper_devs[0]}[/@]", "fstype": "btrfs",
             "options": f"rw,{BTRFS_OPTS},subvol=/@"},
            *[
                {"target": str(ctx.target / rel), "source": f"{mapper_devs[0]}[/{subvol}]", "fstype": "btrfs",
                 "options": f"rw,{BTRFS_OPTS},subvol=/{subvol}"}
                for subvol, rel in EXTRA_SUBVOLUMES
            ],
            {"target": str(ctx.target / esp_mount.lstrip("/")), "source": efi_devs[0], "fstype": "vfat",
             "options": "rw"},
        ],
        mapper_devs[0],
    )
    ctx.state["root_image_extra_devices"] = mapper_devs[1:]
    ctx.state["root_image_raid_profile"] = profile

    storage = ctx.omarchy_install.setdefault("storage", {})
    storage.update(
        {
            "esp_device": efi_devs[0],
            "esp_devices": efi_devs if esp_mirror else efi_devs[:1],
            "root_device": root_devs[0],
            "root_devices": root_devs,
            "root_mapper": mapper_devs[0],
            # Bare mapper names: crypttab's first field and rd.luks.name= take
            # these, and cleanup names them to omarchy-release-install-target.
            "root_mappers": mappers,
            "luks_uuid": luks_uuids[0],
            "luks_uuids": luks_uuids,
        }
    )
    # The dashboard's successful release only sees what findmnt shows (the
    # first mapper), so name every member for it.
    root_mappers_file = ctx.state_dir / "root_mappers"
    root_mappers_file.parent.mkdir(parents=True, exist_ok=True)
    root_mappers_file.write_text("\n".join(mappers) + "\n")

    info(
        f"› multi-disk layout ready: {len(disks)} disks, Btrfs {profile}, "
        f"esp={efi_devs[0]}, root={mapper_devs[0]}"
    )


def _sync_fat_tree(source: Path, destination: Path) -> None:
    """Make `destination` hold exactly what `source` holds.

    FAT is case-insensitive, so a file that only changed case would otherwise
    exist twice or keep its old name: everything is removed first and copied
    from scratch.
    """
    for entry in destination.iterdir():
        if entry.is_dir() and not entry.is_symlink():
            shutil.rmtree(entry)
        else:
            entry.unlink()
    for entry in source.iterdir():
        target = destination / entry.name
        if entry.is_dir() and not entry.is_symlink():
            shutil.copytree(entry, target, symlinks=True)
        else:
            shutil.copy2(entry, target, follow_symlinks=False)


def mirror_boot_esps(ctx) -> None:
    """Copy the mounted boot ESP onto every mirror ESP and record the mirrors
    for the runtime, which keeps them in step after kernel updates."""
    from .phases_impl import _boot_intent, _time_step

    storage = (getattr(ctx, "omarchy_install", None) or {}).get("storage") or {}
    esp_devices = storage.get("esp_devices") or []
    if len(esp_devices) < 2:
        return
    primary = storage.get("esp_device") or esp_devices[0]
    primary_mount = ctx.target / _boot_intent(ctx)["esp_mount"].lstrip("/")

    mirrors = [device for device in esp_devices if device != primary]
    partuuids = []
    with _time_step("BOOT.mirror_esps"):
        for index, device in enumerate(mirrors):
            mountpoint = ctx.state_dir / f"boot-mirror-{index}"
            mountpoint.mkdir(parents=True, exist_ok=True)
            try:
                _mount(device, mountpoint, fstype="vfat")
                _sync_fat_tree(primary_mount, mountpoint)
                partuuids.append(capture(["lsblk", "-dno", "PARTUUID", device]).stdout.strip().lower())
                subprocess.run(["sync", "-f", str(mountpoint)], check=True, capture_output=True)
            finally:
                subprocess.run(["umount", str(mountpoint)], check=False, capture_output=True)

    conf = ctx.target / BOOT_MIRRORS_CONF
    conf.parent.mkdir(parents=True, exist_ok=True)
    lines = [
        "# ESPs that mirror /boot, one PARTUUID per line.",
        "# Written by the Omarchy installer; omarchy-boot-mirror keeps them in sync.",
        *[f"PARTUUID={uuid}" for uuid in partuuids if uuid],
    ]
    conf.write_text("\n".join(lines) + "\n")
    info(f"› mirrored the boot ESP onto {len(partuuids)} more disk(s)")


def _tree_entries(root: Path) -> dict[str, int]:
    """Every file below root as relative path -> size, and every directory as
    path -> -1, so a mirror missing an entry or holding a different file is
    told apart from the primary."""
    entries: dict[str, int] = {}
    for path in sorted(root.rglob("*")):
        rel = str(path.relative_to(root))
        if path.is_dir():
            entries[rel] = -1
        elif path.is_file():
            entries[rel] = path.stat().st_size
    return entries


def validate_boot_mirrors(ctx) -> None:
    """Every mirror ESP holds what the primary ESP holds.

    The mirrors are not in fstab, so each is mounted read-only for the check
    by its PARTUUID and compared with the mounted boot ESP."""
    from .phases_impl import _boot_intent

    storage = (getattr(ctx, "omarchy_install", None) or {}).get("storage") or {}
    esp_devices = storage.get("esp_devices") or []
    if len(esp_devices) < 2:
        return
    primary = storage.get("esp_device") or esp_devices[0]
    primary_mount = ctx.target / _boot_intent(ctx)["esp_mount"].lstrip("/")
    expected = _tree_entries(primary_mount)

    mirrors = [device for device in esp_devices if device != primary]
    for index, device in enumerate(mirrors):
        mountpoint = ctx.state_dir / f"boot-mirror-check-{index}"
        mountpoint.mkdir(parents=True, exist_ok=True)
        try:
            _mount(device, mountpoint, options=["ro"], fstype="vfat")
            actual = _tree_entries(mountpoint)
        finally:
            subprocess.run(["umount", str(mountpoint)], check=False, capture_output=True)
        if actual != expected:
            missing = sorted(set(expected) - set(actual))[:1]
            extra = sorted(set(actual) - set(expected))[:1]
            differ = sorted(name for name in set(expected) & set(actual) if expected[name] != actual[name])[:1]
            detail = (
                f"missing {missing[0]}" if missing
                else f"unexpected {extra[0]}" if extra
                else f"{differ[0]} differs" if differ
                else "different contents"
            )
            raise RuntimeError(f"the boot mirror on {device} does not match the boot ESP: {detail}")
    info(f"› {len(esp_devices) - 1} boot mirror(s) match the ESP")


def rollback_multi_disk_parts(ctx) -> None:
    """Idempotently close the mappers and delete the partitions an aborted
    multi-disk install made, highest partition number first."""
    state = getattr(ctx, "state", None)
    if not isinstance(state, dict):
        return
    created = state.get("multi_disk_created")
    if not isinstance(created, dict):
        return
    for mapper in reversed(created.get("mappers") or []):
        subprocess.run(["cryptsetup", "close", str(mapper)], check=False, capture_output=True, text=True)
    for disk, parts in (created.get("disks") or {}).items():
        for num in sorted({int(n) for n in parts}, reverse=True):
            subprocess.run(
                ["parted", "--script", str(disk), "rm", str(num)], check=False, capture_output=True, text=True
            )
        subprocess.run(["partprobe", str(disk)], check=False, capture_output=True, text=True)
        fs.settle_disk_devices(str(disk))
        parts.clear()
    (created.get("mappers") or []).clear()
