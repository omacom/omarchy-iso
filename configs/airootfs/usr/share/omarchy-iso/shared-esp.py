"""Detect EFI System Partitions on a disk that hold other OS boot files."""

import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

IGNORED_EFI_DIRS = {
    "boot", "limine", "omarchy", "systemd", "linux", "tools", "keys",
    "apple", "dell", "hp", "lenovo", "asus", "acer", "msi", "toshiba",
    "insyde", "ami", "phoenix", "intel", "amd", "nvidia", "qcom", "qualcomm",
}

KNOWN_NAMES = {
    "microsoft": "Windows", "ubuntu": "Ubuntu", "fedora": "Fedora",
    "debian": "Debian", "arch": "Arch Linux", "opensuse": "openSUSE",
    "nixos": "NixOS", "manjaro": "Manjaro", "freebsd": "FreeBSD",
    "pop": "Pop!_OS", "kali": "Kali Linux", "mint": "Linux Mint",
}


def _scandir(path):
    with os.scandir(path) as entries:
        return list(entries)


def _has_efi(path):
    for entry in _scandir(path):
        if entry.is_symlink():
            continue
        if entry.is_file(follow_symlinks=False) and entry.name.lower().endswith(".efi"):
            return True
        if entry.is_dir(follow_symlinks=False) and _has_efi(entry.path):
            return True
    return False


def _child_dir(parent, name_lower):
    for entry in _scandir(parent):
        if not entry.is_symlink() and entry.is_dir(follow_symlinks=False) and entry.name.lower() == name_lower:
            return Path(entry.path)
    return None


def _omarchy_limine_ukis(esp_root):
    conf = next(
        (
            e for e in _scandir(esp_root)
            if not e.is_symlink() and e.is_file(follow_symlinks=False) and e.name.lower() == "limine.conf"
        ),
        None,
    )
    if conf is None:
        return set()
    ukis = set()
    in_omarchy = False
    for line in Path(conf.path).read_text(errors="ignore").splitlines():
        stripped = line.strip()
        if stripped.startswith("/") and not stripped.startswith("//"):
            in_omarchy = "omarchy" in stripped.lower()
        elif in_omarchy:
            ukis.update(
                m.lower() for m in re.findall(r"/efi/linux/([0-9a-f]{32}_linux[^/\s]*\.efi)", stripped, re.IGNORECASE)
            )
    return ukis


def find_other_os_loaders(esp_root):
    esp_root = Path(esp_root)
    loaders = []

    efi_dir = _child_dir(esp_root, "efi")
    if efi_dir is not None:
        for entry in sorted(_scandir(efi_dir), key=lambda e: e.name.lower()):
            if entry.is_symlink() or not entry.is_dir(follow_symlinks=False):
                continue
            key = entry.name.lower()
            if key == "linux":
                legacy_ukis = _omarchy_limine_ukis(esp_root)
                if any(
                    not u.is_symlink()
                    and u.is_file(follow_symlinks=False)
                    and u.name.lower().endswith(".efi")
                    and not u.name.lower().startswith(("omarchy_", "omarchy-"))
                    and u.name.lower() not in legacy_ukis
                    for u in _scandir(entry.path)
                ):
                    loaders.append("another OS")
                continue
            if key not in IGNORED_EFI_DIRS and _has_efi(entry.path):
                label = KNOWN_NAMES.get(key, entry.name.replace("\t", " ").replace("\n", " ").strip())
                if label:
                    loaders.append(label)

    loader_dir = _child_dir(esp_root, "loader")
    entries_dir = _child_dir(loader_dir, "entries") if loader_dir is not None else None
    if entries_dir is not None and any(
        not c.is_symlink()
        and c.is_file(follow_symlinks=False)
        and c.name.lower().endswith(".conf")
        and not c.name.lower().startswith("omarchy")
        for c in _scandir(entries_dir)
    ):
        loaders.append("another OS")

    return list(dict.fromkeys(loaders))


def _probe_partition(part, mounted):
    if mounted:
        return find_other_os_loaders(mounted)
    tmp_mp = tempfile.mkdtemp(prefix="omarchy-esp-")
    mount_ok = False
    try:
        mount = subprocess.run(["mount", "-t", "vfat", "-o", "ro", part, tmp_mp], capture_output=True, text=True)
        if mount.returncode != 0:
            raise OSError(f"mount failed for {part}: {mount.stderr.strip()}")
        mount_ok = True
        return find_other_os_loaders(tmp_mp)
    finally:
        if mount_ok:
            umount = subprocess.run(["umount", tmp_mp], capture_output=True, text=True)
            if umount.returncode != 0:
                print(f"shared-esp: umount failed for {tmp_mp}: {umount.stderr.strip()}", file=sys.stderr)
            else:
                os.rmdir(tmp_mp)
        else:
            os.rmdir(tmp_mp)


def probe_disk(disk):
    result = subprocess.run(
        ["lsblk", "--json", "--list", "--output", "PATH,TYPE,FSTYPE,MOUNTPOINTS", disk],
        check=True, capture_output=True, text=True,
    )
    parts, loaders, errors = [], [], []
    for dev in json.loads(result.stdout).get("blockdevices", []):
        if dev.get("type") != "part" or (dev.get("fstype") or "").lower() != "vfat":
            continue
        part = dev.get("path")
        if not part:
            continue
        mounted = next((m for m in (dev.get("mountpoints") or []) if m), None)
        try:
            found = _probe_partition(part, mounted)
        except OSError as error:
            errors.append(str(error))
            continue
        if found:
            parts.append(part)
            loaders.extend(found)
    if errors and not parts:
        raise OSError("; ".join(errors))
    return parts, list(dict.fromkeys(loaders))


def main():
    if len(sys.argv) != 2 or not sys.argv[1]:
        sys.exit("Usage: shared-esp.py <disk>")
    parts, loaders = probe_disk(sys.argv[1])
    if parts and loaders:
        print(f"{', '.join(parts)}\t{', '.join(loaders)}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"shared-esp: {error}")
