"""The damaged images image-write-test.sh builds are damaged where it says."""
import struct
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from image_write_images import ZSTD_MAGIC, bad_block, short_frame, short_inode


class BadBlock(unittest.TestCase):
    data = b"head" + ZSTD_MAGIC + b"a" * 36 + ZSTD_MAGIC + b"tail"

    def test_replaces_one_block_and_nothing_else(self):
        for kind in ("zeros", "short"):
            out = bad_block(self.data, 4, kind)
            self.assertEqual((out[:4], out[44:]), (self.data[:4], self.data[44:]))
            self.assertNotEqual(out[4:44], self.data[4:44])
        self.assertEqual(bad_block(self.data, 4, "zeros")[4:44], bytes(40))

    def test_short_frame_fills_the_block_and_holds_nine_bytes_less(self):
        frame = short_frame(40)
        self.assertEqual(len(frame), 40)
        self.assertEqual(frame[5], 31)  # the content size
        header = int.from_bytes(frame[6:9], "little")
        self.assertEqual((header & 1, header >> 1 & 3, header >> 3), (1, 0, 31))  # last, raw, size

    def test_refuses_what_it_cannot_build(self):
        with self.assertRaises(ValueError):
            bad_block(self.data, 5, "zeros")
        for size in (9, 265):
            with self.assertRaises(ValueError):
                short_frame(size)


class ShortInode(unittest.TestCase):
    def image(self, header):
        data = bytearray(160)
        struct.pack_into("<QQ", data, 64, 96, 150)
        struct.pack_into("<HH", data, 96, header, 9)
        return bytes(data)

    def test_cuts_the_table_to_the_bytes_left(self):
        out = short_inode(self.image(0x8000 | 52), 2, 20)
        self.assertEqual(struct.unpack_from("<QQ", out, 64), (96, 118))
        self.assertEqual(struct.unpack_from("<HH", out, 96), (0x8000 | 20, 2))

    def test_refuses_a_compressed_table(self):
        with self.assertRaises(ValueError):
            short_inode(self.image(52), 2, 20)


if __name__ == "__main__":
    unittest.main()
