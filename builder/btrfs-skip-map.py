#!/usr/bin/env python3
"""Build a deterministic frame skip bitmap for an unmounted single-device Btrfs image.

Reads the image's superblock, CHUNK_TREE, and EXTENT_TREE via `btrfs inspect-internal`
and emits a bit-packed skip map (LSB-first: bit k == 1 means frame k holds no allocated
Btrfs data, metadata, or superblock copy and may be skipped when writing to a target).

Every allocated byte accounted in super.bytes_used must map through a SINGLE or DUP
chunk to physical offsets inside the image; any mismatch or unsupported layout fails
closed with a non-zero exit status.
"""

from bisect import bisect_right
import os
import re
import signal
import subprocess
import sys
import tempfile

ALIGN = 4096
MAX_FRAME = 16 << 20
SUPERBLOCK_SIZE = 4096
SUPERBLOCK_OFFSETS = (65536, 64 * 1024 * 1024, 256 * 1024 * 1024 * 1024)
ALLOWED_CHUNK_FLAGS = frozenset({"DATA", "SYSTEM", "METADATA", "DUP", "SINGLE"})
CHUNK_TYPE_FLAGS = frozenset({"DATA", "SYSTEM", "METADATA"})
# Known single-device CHUNK_TREE+EXTENT_TREE-compatible incompat bits from <linux/btrfs.h>:
# MIXED_BACKREF (0), DEFAULT_SUBVOL (1), MIXED_GROUPS (2), COMPRESS_LZO (3),
# COMPRESS_ZSTD (4), BIG_METADATA (5), EXTENDED_IREF (6), SKINNY_METADATA (8),
# NO_HOLES (9), METADATA_UUID (10), SIMPLE_QUOTA (16).
# Rejects RAID56, RAID1C34, ZONED, EXTENT_TREE_V2, RAID_STRIPE_TREE, REMAP_TREE,
# and any unknown future layout-changing bit.
SUPPORTED_INCOMPAT = (
    (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4)
    | (1 << 5) | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10)
    | (1 << 16)
)

CHUNK_ITEM_RE = re.compile(r"^\titem \d+ key \(FIRST_CHUNK_TREE CHUNK_ITEM (\d+)\)")
CHUNK_META_RE = re.compile(r"^\t\tlength (\d+) owner \d+ stripe_len \d+ type (\S+)")
NUM_STRIPES_RE = re.compile(r"^\t\tnum_stripes (\d+) ")
STRIPE_RE = re.compile(r"^\t\t\tstripe (\d+) devid (\d+) offset (\d+)")
EXTENT_ITEM_RE = re.compile(r"^\titem \d+ key \((\d+) (EXTENT_ITEM|METADATA_ITEM) (\d+)\)")


def _is_power_of_two(n: int) -> bool:
    return n > 0 and (n & (n - 1)) == 0


def superblock_frames(img_size: int, block_size: int) -> set[int]:
    """Return frame indices overlapped by Btrfs superblock copies inside img_size."""
    frames: set[int] = set()
    for off in SUPERBLOCK_OFFSETS:
        if off >= img_size:
            continue
        end = min(off + SUPERBLOCK_SIZE, img_size)
        for k in range(off // block_size, (end - 1) // block_size + 1):
            frames.add(k)
    return frames


def _parse_super(text: str, img_size: int) -> tuple[int, int, int]:
    fields: dict[str, str] = {}
    for line in text.splitlines():
        if not line or line[0].isspace():
            continue
        parts = line.split(None, 1)
        if len(parts) == 2:
            fields[parts[0]] = parts[1].strip()

    magic = fields.get("magic")
    if magic != "_BHRfS_M [match]":
        raise ValueError(f"bad superblock magic: {magic!r}")
    csum = fields.get("csum", "")
    if not csum.endswith("[match]"):
        raise ValueError(f"bad superblock csum: {csum!r}")

    def req_int(key: str, base: int = 10) -> int:
        if key not in fields:
            raise ValueError(f"superblock missing {key}")
        return int(fields[key].split()[0], base)

    num_devices = req_int("num_devices")
    if num_devices != 1:
        raise ValueError(f"unsupported num_devices={num_devices} (expected 1)")

    devid = req_int("dev_item.devid")
    if devid != 1:
        raise ValueError(f"unsupported dev_item.devid={devid} (expected 1)")

    log_root = req_int("log_root")
    if log_root != 0:
        raise ValueError(f"dirty filesystem: log_root={log_root} (expected 0)")

    incompat = req_int("incompat_flags", 16)
    if incompat & ~SUPPORTED_INCOMPAT:
        raise ValueError(f"unsupported incompat_flags={hex(incompat)}")

    sectorsize = req_int("sectorsize")
    nodesize = req_int("nodesize")
    if not _is_power_of_two(sectorsize) or not (4096 <= sectorsize <= 65536):
        raise ValueError(f"invalid sectorsize={sectorsize}")
    if not _is_power_of_two(nodesize) or not (4096 <= nodesize <= 65536):
        raise ValueError(f"invalid nodesize={nodesize}")

    total_bytes = req_int("total_bytes")
    bytes_used = req_int("bytes_used")
    if total_bytes <= 0 or total_bytes > img_size:
        raise ValueError(f"superblock total_bytes={total_bytes} outside img_size={img_size}")
    if bytes_used <= 0 or bytes_used > total_bytes:
        raise ValueError(f"invalid superblock bytes_used={bytes_used} (total_bytes={total_bytes})")

    return nodesize, sectorsize, bytes_used


def _parse_chunks(
    text: str, img_size: int, sectorsize: int
) -> tuple[list[int], list[tuple[int, int, tuple[int, ...]]]]:
    raw_chunks: list[tuple[int, int, tuple[int, ...]]] = []
    in_leaf = False
    cur: dict | None = None

    def flush() -> None:
        nonlocal cur
        if cur is None:
            return
        logical = cur["logical"]
        length = cur["length"]
        type_str = cur["type"]
        num_stripes = cur["num_stripes"]
        stripes = cur["stripes"]
        cur = None

        if length is None or type_str is None or num_stripes is None:
            raise ValueError(f"incomplete CHUNK_ITEM at logical {logical}")
        if length <= 0 or length % sectorsize != 0:
            raise ValueError(f"invalid chunk length {length} at logical {logical}")

        flags = {part.upper() for part in type_str.split("|") if part}
        if not flags or not (flags <= ALLOWED_CHUNK_FLAGS) or not (flags & CHUNK_TYPE_FLAGS):
            raise ValueError(f"unsupported chunk type {type_str!r} at logical {logical}")
        if "DUP" in flags and "SINGLE" in flags:
            raise ValueError(f"conflicting chunk profile {type_str!r} at logical {logical}")

        expected_stripes = 2 if "DUP" in flags else 1
        if num_stripes != expected_stripes or len(stripes) != expected_stripes:
            raise ValueError(
                f"chunk at logical {logical} ({type_str}) has {len(stripes)}/{num_stripes} "
                f"stripes, expected {expected_stripes}"
            )

        offsets: list[int] = []
        for expected_idx, (idx, devid, off) in enumerate(stripes):
            if idx != expected_idx:
                raise ValueError(f"chunk at logical {logical}: stripe index {idx} != {expected_idx}")
            if devid != 1:
                raise ValueError(f"chunk at logical {logical}: unsupported stripe devid {devid}")
            if off < 0 or off + length > img_size:
                raise ValueError(
                    f"chunk at logical {logical}: stripe [{off}, {off + length}) "
                    f"exceeds img_size {img_size}"
                )
            offsets.append(off)

        raw_chunks.append((logical, logical + length, tuple(offsets)))

    for line in text.splitlines():
        if line.startswith("leaf "):
            flush()
            in_leaf = True
            continue
        if line.startswith("node "):
            flush()
            in_leaf = False
            continue
        if not in_leaf:
            continue
        if line.startswith("\titem "):
            flush()
            m = CHUNK_ITEM_RE.match(line)
            if m:
                cur = {
                    "logical": int(m.group(1)),
                    "length": None,
                    "type": None,
                    "num_stripes": None,
                    "stripes": [],
                }
            continue
        if cur is None:
            continue
        m = CHUNK_META_RE.match(line)
        if m:
            cur["length"] = int(m.group(1))
            cur["type"] = m.group(2)
            continue
        m = NUM_STRIPES_RE.match(line)
        if m:
            cur["num_stripes"] = int(m.group(1))
            continue
        m = STRIPE_RE.match(line)
        if m:
            cur["stripes"].append((int(m.group(1)), int(m.group(2)), int(m.group(3))))

    flush()
    if not raw_chunks:
        raise ValueError("no chunks parsed from CHUNK_TREE")

    raw_chunks.sort(key=lambda c: c[0])
    for prev, nxt in zip(raw_chunks, raw_chunks[1:]):
        if prev[1] > nxt[0]:
            raise ValueError(f"overlapping logical chunks [{prev[0]}, {prev[1]}) and [{nxt[0]}, {nxt[1]})")

    starts = [c[0] for c in raw_chunks]
    return starts, raw_chunks


def build_skip_bitmap_from_streams(
    img_size: int,
    block_size: int,
    super_text: str,
    chunk_text: str,
    extent_lines,
) -> bytes:
    """Compute skip bitmap bytes from parsed `btrfs inspect-internal` outputs."""
    if not _is_power_of_two(block_size) or not (ALIGN <= block_size <= MAX_FRAME):
        raise ValueError(f"invalid block_size={block_size}")
    if img_size <= 0 or img_size % ALIGN != 0:
        raise ValueError(f"invalid img_size={img_size} (must be positive multiple of {ALIGN})")

    nodesize, sectorsize, bytes_used = _parse_super(super_text, img_size)
    chunk_starts, chunks = _parse_chunks(chunk_text, img_size, sectorsize)

    nframes = (img_size + block_size - 1) // block_size
    used = bytearray(nframes)
    for k in superblock_frames(img_size, block_size):
        used[k] = 1

    in_leaf = False
    accounted = 0
    prev_end = 0
    for line in extent_lines:
        if line.startswith("\titem "):
            if not in_leaf:
                continue
            m = EXTENT_ITEM_RE.match(line)
            if not m:
                continue
            ext_start = int(m.group(1))
            kind = m.group(2)
            val = int(m.group(3))
            if kind == "METADATA_ITEM":
                if val > 7:
                    raise ValueError(f"invalid METADATA_ITEM level {val} at logical {ext_start}")
                length = nodesize
            else:
                length = val
                if length <= 0 or length % sectorsize != 0:
                    raise ValueError(f"invalid EXTENT_ITEM length {length} at logical {ext_start}")

            if ext_start < prev_end:
                raise ValueError(
                    f"out-of-order or overlapping extent at logical {ext_start} (prev_end={prev_end})"
                )
            prev_end = ext_start + length

            idx = bisect_right(chunk_starts, ext_start) - 1
            if idx < 0:
                raise ValueError(f"extent [{ext_start}, {ext_start + length}) falls before first chunk")
            c_start, c_end, stripes = chunks[idx]
            if ext_start + length > c_end:
                raise ValueError(
                    f"extent [{ext_start}, {ext_start + length}) not contained in chunk [{c_start}, {c_end})"
                )

            accounted += length
            rel = ext_start - c_start
            for stripe_off in stripes:
                p0 = stripe_off + rel
                p1 = p0 + length
                f0 = p0 // block_size
                f1 = (p1 - 1) // block_size
                used[f0 : f1 + 1] = b"\x01" * (f1 - f0 + 1)
        elif line.startswith("leaf "):
            in_leaf = True
        elif line.startswith("node "):
            in_leaf = False

    if accounted != bytes_used:
        raise ValueError(
            f"EXTENT_TREE bytes_used mismatch: accounted={accounted}, super.bytes_used={bytes_used}"
        )

    bm = bytearray((nframes + 7) // 8)
    for k, is_used in enumerate(used):
        if not is_used:
            bm[k >> 3] |= 1 << (k & 7)
    return bytes(bm)


def _run_btrfs(args: list[str], env: dict[str, str]) -> str:
    res = subprocess.run(
        ["btrfs", "inspect-internal", *args],
        capture_output=True,
        text=True,
        env=env,
    )
    if res.returncode != 0:
        raise RuntimeError(f"btrfs inspect-internal {args[0]} failed ({res.returncode}): {res.stderr.strip()}")
    return res.stdout


def build_skip_bitmap(img_path: str, block_size: int) -> tuple[bytes, int]:
    """Inspect img_path with btrfs-progs and return (bitmap_bytes, nframes)."""
    img_size = os.path.getsize(img_path)
    env = {**os.environ, "LC_ALL": "C"}
    super_text = _run_btrfs(["dump-super", img_path], env)
    chunk_text = _run_btrfs(["dump-tree", "--noscan", "-t", "chunk", img_path], env)

    with tempfile.TemporaryFile(mode="w+t") as err_file:
        proc = subprocess.Popen(
            ["btrfs", "inspect-internal", "dump-tree", "--noscan", "-t", "extent", img_path],
            stdout=subprocess.PIPE,
            stderr=err_file,
            text=True,
            env=env,
        )
        assert proc.stdout is not None
        bm = b""
        parse_err: ValueError | None = None
        try:
            bm = build_skip_bitmap_from_streams(
                img_size=img_size,
                block_size=block_size,
                super_text=super_text,
                chunk_text=chunk_text,
                extent_lines=proc.stdout,
            )
        except ValueError as exc:
            parse_err = exc
        finally:
            proc.stdout.close()
            rc = proc.wait()
        if rc != 0 and not (parse_err is not None and rc == -signal.SIGPIPE):
            err_file.seek(0)
            raise RuntimeError(
                f"btrfs inspect-internal dump-tree -t extent failed ({rc}): {err_file.read().strip()}"
            )
        if parse_err is not None:
            raise parse_err

    nframes = (img_size + block_size - 1) // block_size
    return bm, nframes


def main(argv: list[str]) -> int:
    if len(argv) != 4:
        print("usage: btrfs-skip-map.py IMAGE BLOCK_SIZE OUTPUT", file=sys.stderr)
        return 2
    img_path, bs_str, out_path = argv[1], argv[2], argv[3]
    try:
        block_size = int(bs_str, 10)
    except ValueError:
        print(f"btrfs-skip-map: invalid block size: {bs_str}", file=sys.stderr)
        return 2

    try:
        bm, nframes = build_skip_bitmap(img_path, block_size)
    except (OSError, ValueError, RuntimeError) as exc:
        print(f"btrfs-skip-map: {exc}", file=sys.stderr)
        return 1

    out_dir = os.path.dirname(os.path.abspath(out_path))
    fd, tmp_path = tempfile.mkstemp(prefix=".skip-map-", dir=out_dir)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(bm)
        os.replace(tmp_path, out_path)
    except BaseException:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise

    skipped = sum(b.bit_count() for b in bm)
    used = nframes - skipped
    print(
        f"btrfs-skip-map: {skipped}/{nframes} frames skippable "
        f"({skipped * block_size / 1048576:.1f} MiB skipped, {used * block_size / 1048576:.1f} MiB used)",
        file=sys.stderr,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
