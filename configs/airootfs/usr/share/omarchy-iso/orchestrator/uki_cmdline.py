"""Write this install's kernel cmdline into the pre-built UKI.

The UKI is built with the image, so its embedded .cmdline cannot name the
root. Limine's entry carries the real cmdline and that is all a Limine boot
needs, but EFI/Linux/*.efi is a Boot Loader Specification Type #2 image:
rEFInd, systemd-boot and firmware boot entries run it directly, with no
cmdline. On a legacy Plymouth full-disk install systemd-gpt-auto-generator
finds the root by its GPT type, whereas a free-space install's root is a
plain Linux partition (and a busybox omarchy-splash UKI always requires
root=/cryptdevice= from .cmdline). Without embedded cmdline, direct EFI
boots fail to find the root. A UKI every
later kernel update builds embeds the full cmdline; this makes the first one
do the same.

build-root-image.sh reserves the room: the build-time cmdline ends in one
long placeholder parameter, so .cmdline has room for any real one. Embedding
overwrites those bytes in place, space-padded, and moves nothing: no section
resizes, no ukify run, a few milliseconds. It has to happen before
limine-entry-tool registers the UKI, because the entry pins its BLAKE2B hash.
"""

from __future__ import annotations

import struct
from pathlib import Path

PLACEHOLDER = "omarchy.cmdline_room="
# Match uki_initrd_append.py: Qualcomm UKIs carry ~80-120+ .dtbauto sections,
# whose PE section table exceeds 4 KiB (up to ~1600 sections fit in 64 KiB).
_HEADER_READ = 65536


def _parse_pe_sections(header: bytes) -> tuple[int, int, list[tuple[bytes, int, int, int, int]]] | None:
    """Return (size_of_headers, size_of_image, [(name, virtual_size, virtual_address, raw_size, raw_offset), ...])
    from the PE32+ section table, or None for any malformed or truncated header."""
    if len(header) < 0x40 or header[:2] != b"MZ":
        return None
    pe = struct.unpack_from("<I", header, 0x3C)[0]
    if len(header) < pe + 24 or header[pe:pe + 4] != b"PE\0\0":
        return None
    machine, count = struct.unpack_from("<HH", header, pe + 4)
    optional_size = struct.unpack_from("<H", header, pe + 20)[0]
    if machine not in (0x8664, 0xAA64) or count == 0 or len(header) < pe + 24 + 112:
        return None
    magic = struct.unpack_from("<H", header, pe + 24)[0]
    if magic != 0x20B:
        return None
    num_rva = struct.unpack_from("<I", header, pe + 24 + 108)[0]
    if 112 + num_rva * 8 > optional_size:
        return None
    size_of_image, size_of_headers = struct.unpack_from("<II", header, pe + 24 + 56)
    table = pe + 24 + optional_size
    headers_end = table + 40 * count
    if len(header) < headers_end or size_of_headers < headers_end or size_of_image <= size_of_headers:
        return None
    out = []
    for index in range(count):
        entry = table + 40 * index
        name = header[entry:entry + 8].rstrip(b"\0")
        virtual_size, virtual_address, raw_size, raw_offset = struct.unpack_from("<IIII", header, entry + 8)
        out.append((name, virtual_size, virtual_address, raw_size, raw_offset))
    return size_of_headers, size_of_image, out


def _validate_pe_sections(
    header: bytes,
    file_size: int,
    *,
    require_boot_sections: bool = False,
) -> list[tuple[bytes, int, int, int, int]] | None:
    """Parse and validate PE32+ section headers. Rejects sections overlapping
    declared PE headers (SizeOfHeaders), raw ranges extending past EOF, virtual
    ranges (using raw_size when virtual_size is 0) exceeding SizeOfImage, and
    overlapping nonempty raw or virtual section ranges. When
    require_boot_sections is True, also requires non-empty .linux and .initrd."""
    parsed = _parse_pe_sections(header)
    if parsed is None:
        return None
    size_of_headers, size_of_image, sections = parsed
    has_linux = False
    has_initrd = False
    raw_ranges: list[tuple[int, int]] = []
    virt_ranges: list[tuple[int, int]] = []
    for name, virtual_size, virtual_address, raw_size, raw_offset in sections:
        if raw_size > 0:
            if raw_offset < size_of_headers or raw_offset + raw_size > file_size:
                return None
            raw_ranges.append((raw_offset, raw_offset + raw_size))
        virt_span = virtual_size or raw_size
        if virt_span > 0:
            if virtual_address < size_of_headers or virtual_address + virt_span > size_of_image:
                return None
            virt_ranges.append((virtual_address, virtual_address + virt_span))
        if name == b".linux" and raw_size > 0 and virtual_size > 0:
            has_linux = True
        elif name == b".initrd" and raw_size > 0 and virtual_size > 0:
            has_initrd = True
    for ranges in (raw_ranges, virt_ranges):
        ranges.sort()
        for (_, prev_end), (next_start, _) in zip(ranges, ranges[1:]):
            if prev_end > next_start:
                return None
    if require_boot_sections and not (has_linux and has_initrd):
        return None
    return sections


def _cmdline_section(
    header: bytes,
    file_size: int,
    *,
    require_boot_sections: bool = False,
) -> tuple[int, int] | None:
    """(file offset, byte length) of .cmdline, from the validated PE section table."""
    sections = _validate_pe_sections(header, file_size, require_boot_sections=require_boot_sections)
    if sections is None:
        return None
    for name, virtual_size, _, raw_size, raw_offset in sections:
        if name == b".cmdline":
            return raw_offset, min(virtual_size, raw_size)
    return None


def uki_sections_intact(uki: Path) -> bool:
    """Return True if uki is a valid PE image with intact section bounds and
    non-empty .linux and .initrd boot sections."""
    try:
        with uki.open("rb") as image:
            image.seek(0, 2)
            file_size = image.tell()
            image.seek(0)
            header = image.read(_HEADER_READ)
    except OSError:
        return False
    return _validate_pe_sections(header, file_size, require_boot_sections=True) is not None


def _cmdline_room(image, data: bytes, *, require_boot_sections: bool = False) -> tuple[int, int] | None:
    """Return (offset, room) if image is intact and .cmdline fits data."""
    image.seek(0, 2)
    file_size = image.tell()
    image.seek(0)
    found = _cmdline_section(
        image.read(_HEADER_READ),
        file_size=file_size,
        require_boot_sections=require_boot_sections,
    )
    if found is None:
        return None
    offset, room = found
    image.seek(offset)
    section = image.read(room)
    if PLACEHOLDER.encode() not in section or len(data) > room:
        return None
    return offset, room


def cmdline_fits(uki: Path, cmdline: str, *, require_boot_sections: bool = False) -> bool:
    """Return True if cmdline fits in uki's reserved .cmdline room."""
    data = " ".join(cmdline.split()).encode()
    try:
        with uki.open("rb") as image:
            return _cmdline_room(image, data, require_boot_sections=require_boot_sections) is not None
    except OSError:
        return False


def embed_cmdline(uki: Path, cmdline: str) -> bool:
    """Overwrite the UKI's embedded cmdline. False (UKI untouched) if it cannot."""
    data = " ".join(cmdline.split()).encode()
    with uki.open("r+b") as image:
        found = _cmdline_room(image, data)
        if found is None:
            return False
        offset, room = found
        image.seek(offset)
        image.write(data.ljust(room, b" "))
    return True


def read_cmdline(uki: Path) -> str | None:
    """The UKI's embedded cmdline: in a multi-profile UKI the first .cmdline,
    which is the base every profile without its own boots with. None if the
    image has malformed or overlapping PE sections, any section extends past
    EOF, has no .cmdline, cannot be read, or yields a short read."""
    try:
        with uki.open("rb") as image:
            image.seek(0, 2)
            file_size = image.tell()
            image.seek(0)
            found = _cmdline_section(image.read(_HEADER_READ), file_size=file_size)
            if found is None:
                return None
            offset, length = found
            image.seek(offset)
            data = image.read(length)
    except OSError:
        return None
    if len(data) < length:
        return None
    return data.rstrip(b"\0").decode(errors="replace").strip()


def extract_initrd(uki: Path, dest: Path, extra_cpio: bytes = b"") -> bool:
    """Extract the validated .initrd section of a PE32+ UKI into dest.

    When extra_cpio is supplied, pads the extracted initrd to a 4-byte boundary
    and appends extra_cpio so Linux unpacks both archives sequentially. Returns
    False (and removes any partial dest) if the PE image is malformed, truncated,
    missing .linux/.initrd, or unreadable.
    """
    try:
        with uki.open("rb") as image:
            image.seek(0, 2)
            file_size = image.tell()
            image.seek(0)
            sections = _validate_pe_sections(
                image.read(_HEADER_READ),
                file_size=file_size,
                require_boot_sections=True,
            )
            if sections is None:
                return False
            initrd = next(
                (
                    (raw_offset, min(virtual_size, raw_size))
                    for name, virtual_size, _, raw_size, raw_offset in sections
                    if name == b".initrd"
                ),
                None,
            )
            if initrd is None or initrd[1] <= 0:
                return False
            offset, length = initrd
            image.seek(offset)
            remaining = length
            with dest.open("wb") as out:
                while remaining > 0:
                    chunk = image.read(min(remaining, 1024 * 1024))
                    if not chunk:
                        break
                    out.write(chunk)
                    remaining -= len(chunk)
                if remaining != 0:
                    dest.unlink(missing_ok=True)
                    return False
                if extra_cpio:
                    pad = (-length) & 3
                    if pad:
                        out.write(b"\x00" * pad)
                    out.write(extra_cpio)
    except OSError:
        dest.unlink(missing_ok=True)
        return False
    return True
