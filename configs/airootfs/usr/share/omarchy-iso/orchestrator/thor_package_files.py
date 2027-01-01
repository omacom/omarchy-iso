#!/usr/bin/python3
"""Report the platform, and on a Jetson AGX Thor the raytone-thor-omarchy
packages in a mirror with the regular files each installs, as JSON.

Run as a separate process by the orchestrator's Thor preflight
(orchestrator/phases_impl.py, verify_thor_target_packages): running the
platform detector, listing the mirror directory and reading the packages all
happen here, so a read stuck on a stalled install medium blocks this worker,
which the installer kills after a deadline, and not the installer itself.
"""

from __future__ import annotations

import json
import posixpath
import subprocess
import sys
import tarfile
from pathlib import Path

PACKAGE_GLOB = "raytone-thor-omarchy-[0-9]*.pkg.tar.*"


def detect_platform(detector: Path) -> str:
    """What the image's platform detector prints, as context.hw_platform
    reads it: "" when the detector is absent or fails (an OSError, such as a
    missing /bin/bash, is left to the caller to report)."""
    if not detector.is_file():
        return ""
    # The detector refuses a Bash that was not started in privileged mode.
    result = subprocess.run(["/bin/bash", "-p", str(detector)], capture_output=True, text=True)
    if result.returncode != 0:
        return ""
    return result.stdout.strip()


def package_files(archive: Path) -> list[str]:
    """The paths the archive installs as regular files, symlinks resolved
    within the archive, without a leading ./ or / (what the unpacked
    target's is_file sees)."""
    with tarfile.open(archive, "r:*") as package:
        members = {
            member.name.removeprefix("./").removeprefix("/"): member
            for member in package.getmembers()
            if not member.isdir()
        }
    files = []
    for path in members:
        name, member, seen = path, members[path], {path}
        while member.issym():
            name = posixpath.normpath(posixpath.join(posixpath.dirname(name), member.linkname))
            name = name.removeprefix("./").removeprefix("/")
            if name in seen or name not in members:
                member = None
                break
            seen.add(name)
            member = members[name]
        if member is not None and member.isfile():
            files.append(path)
    return sorted(files)


def mirror_packages(mirror: Path) -> list[dict[str, object]]:
    entries: list[dict[str, object]] = []
    for archive in sorted(mirror.glob(PACKAGE_GLOB)):
        if archive.name.endswith(".sig"):
            continue
        entry: dict[str, object] = {"name": archive.name}
        try:
            entry["files"] = package_files(archive)
        except Exception as exc:  # noqa: BLE001 - reported to the installer
            entry["error"] = f"{type(exc).__name__}: {exc}"
        entries.append(entry)
    return entries


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        json.dump({"error": "usage: thor_package_files.py <mirror> <detector>"}, sys.stdout)
        return 0
    try:
        platform = detect_platform(Path(argv[2]))
        if platform != "aarch64-thor":
            json.dump({"platform": platform}, sys.stdout)
            return 0
        archives = mirror_packages(Path(argv[1]))
    except Exception as exc:  # noqa: BLE001 - reported to the installer
        json.dump({"error": f"{type(exc).__name__}: {exc}"}, sys.stdout)
        return 0
    json.dump({"platform": platform, "archives": archives}, sys.stdout)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
