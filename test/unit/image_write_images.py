"""Builds the damaged images image-write-test.sh gives the image writer.

  image_write_images.py bad-block IN OUT BLOCK_OFFSET zeros|short
  image_write_images.py short-inode IN OUT INODE_TYPE BYTES_LEFT
"""
import struct
import sys

ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"
META_STORED = 0x8000


def short_frame(size):
    """A whole zstd frame of `size` bytes that decodes to only size - 9: one raw block."""
    n = size - 9
    if not 0 < n < 256:
        raise ValueError(f"no such frame of {size} bytes")
    return ZSTD_MAGIC + bytes([0x20, n]) + (n << 3 | 1).to_bytes(3, "little") + b"x" * n


def bad_block(data, start, kind):
    """`data` with the compressed block at `start` replaced. The next block starts right after it."""
    if data[start:start + 4] != ZSTD_MAGIC:
        raise ValueError(f"no compressed block at byte {start}")
    size = data.index(ZSTD_MAGIC, start + 1) - start
    block = bytes(size) if kind == "zeros" else short_frame(size)
    return data[:start] + block + data[start + size:]


def short_inode(data, kind, size):
    """`data` with the inode table, which is not compressed, cut to `size` bytes of an inode of type `kind`."""
    table, = struct.unpack_from("<Q", data, 64)
    if not struct.unpack_from("<H", data, table)[0] & META_STORED:
        raise ValueError("inode table is not stored")
    out = bytearray(data)
    struct.pack_into("<HH", out, table, META_STORED | size, kind)
    struct.pack_into("<Q", out, 72, table + 2 + size)
    return bytes(out)


def main(argv):
    command, source, output, a, b = argv
    with open(source, "rb") as f:
        data = f.read()
    if command == "bad-block":
        data = bad_block(data, int(a), b)
    elif command == "short-inode":
        data = short_inode(data, int(a), int(b))
    else:
        raise SystemExit(f"unknown command {command}")
    with open(output, "wb") as f:
        f.write(data)


if __name__ == "__main__":
    main(sys.argv[1:])
