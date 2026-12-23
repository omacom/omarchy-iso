"""Unit and dirty-LUKS integration tests for builder/btrfs-skip-map.py."""

import importlib.util
import io
import os
import random
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "builder/btrfs-skip-map.py"
IMAGE_WRITE_SRC = ROOT / "builder/omarchy-image-write.c"


def load_module():
    spec = importlib.util.spec_from_file_location("btrfs_skip_map", SCRIPT)
    if spec is None or spec.loader is None:
        raise FileNotFoundError(SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


VALID_SUPER = """\
superblock: bytenr=65536, device=/tmp/test.img
---------------------------------------------------------
csum_type\t\t0 (crc32c)
csum_size\t\t4
csum\t\t\t0x09f4eae0 [match]
bytenr\t\t\t65536
flags\t\t\t0x1
\t\t\t( WRITTEN )
magic\t\t\t_BHRfS_M [match]
log_root\t\t0
total_bytes\t\t134217728
bytes_used\t\t40960
sectorsize\t\t4096
nodesize\t\t16384
num_devices\t\t1
incompat_flags\t\t0x361
dev_item.devid\t\t1
"""

VALID_CHUNKS = """\
chunk tree
leaf 22036480 items 4 free space 15781 generation 8 owner CHUNK_TREE
\titem 0 key (DEV_ITEMS DEV_ITEM 1) itemoff 16185 itemsize 98
\t\tdevid 1 total_bytes 134217728 bytes_used 92274688
\titem 1 key (FIRST_CHUNK_TREE CHUNK_ITEM 1048576) itemoff 16105 itemsize 80
\t\tlength 8388608 owner 2 stripe_len 65536 type DATA|single
\t\tnum_stripes 1 sub_stripes 1
\t\t\tstripe 0 devid 1 offset 2097152
\titem 2 key (FIRST_CHUNK_TREE CHUNK_ITEM 20971520) itemoff 15993 itemsize 112
\t\tlength 8388608 owner 2 stripe_len 65536 type METADATA|DUP
\t\tnum_stripes 2 sub_stripes 1
\t\t\tstripe 0 devid 1 offset 20971520
\t\t\tstripe 1 devid 1 offset 29360128
"""

VALID_EXTENTS = """\
extent tree
node 20971520 level 1 items 1 free space 480 generation 10 owner EXTENT_TREE
\tkey (1048576 EXTENT_ITEM 8192) block 20987904 gen 10
leaf 20987904 items 3 free space 15000 generation 10 owner EXTENT_TREE
\titem 0 key (1048576 EXTENT_ITEM 8192) itemoff 16000 itemsize 53
\t\trefs 1 gen 6 flags DATA
\titem 1 key (20971520 METADATA_ITEM 1) itemoff 15900 itemsize 33
\t\trefs 1 gen 10 flags TREE_BLOCK
\titem 2 key (20987904 EXTENT_ITEM 16384) itemoff 15800 itemsize 53
\t\trefs 1 gen 10 flags TREE_BLOCK
"""


class ParserUnitTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.mod = load_module()

    def test_valid_single_and_dup_and_superblocks(self):
        img_size = 128 * 1024 * 1024  # 128 MiB -> superblocks at 64 KiB and 64 MiB
        block_size = 262144  # 256 KiB -> 512 frames
        bm = self.mod.build_skip_bitmap_from_streams(
            img_size=img_size,
            block_size=block_size,
            super_text=VALID_SUPER,
            chunk_text=VALID_CHUNKS,
            extent_lines=io.StringIO(VALID_EXTENTS),
        )
        self.assertEqual(len(bm), 512 // 8)

        def is_skipped(frame_idx):
            return bool((bm[frame_idx >> 3] >> (frame_idx & 7)) & 1)

        # Used frames:
        # - superblock 0 at 64 KiB -> frame 0
        # - superblock 1 at 64 MiB -> frame 256
        # - DATA extent logical 1 MiB -> physical 2 MiB (8 KiB) -> frame 8
        # - METADATA extents logical 20 MiB (16 KiB) + 20 MiB + 16 KiB (16 KiB)
        #   DUP stripe 0 -> physical 20 MiB -> frame 80
        #   DUP stripe 1 -> physical 28 MiB -> frame 112
        expected_used = {0, 8, 80, 112, 256}
        for k in range(512):
            self.assertEqual(
                is_skipped(k),
                k not in expected_used,
                f"frame {k}: expected skip={k not in expected_used}",
            )

    def test_cross_frame_extent_and_partial_trailing_frame_zero_bits(self):
        # 11 frames (2816 KiB - 248 KiB = 10*256 KiB + 8 KiB) -> 2 bitmap bytes, bits 11..15 must be 0
        block_size = 262144
        img_size = 10 * block_size + 8192
        super_text = VALID_SUPER.replace("total_bytes\t\t134217728", f"total_bytes\t\t{img_size}").replace(
            "bytes_used\t\t40960", "bytes_used\t\t8192"
        )
        # Place 8 KiB extent straddling frame 1 and frame 2 boundary (physical 512 KiB - 4 KiB)
        chunks = """\
leaf 1 items 1
\titem 0 key (FIRST_CHUNK_TREE CHUNK_ITEM 262144) itemoff 0 itemsize 80
\t\tlength 1048576 owner 2 stripe_len 65536 type DATA|single
\t\tnum_stripes 1 sub_stripes 1
\t\t\tstripe 0 devid 1 offset 262144
"""
        extents = """\
leaf 2 items 1
\titem 0 key (520192 EXTENT_ITEM 8192) itemoff 0 itemsize 53
"""
        bm = self.mod.build_skip_bitmap_from_streams(
            img_size=img_size,
            block_size=block_size,
            super_text=super_text,
            chunk_text=chunks,
            extent_lines=io.StringIO(extents),
        )
        self.assertEqual(len(bm), 2)
        # Unused trailing bits (bits 11..15) MUST be 0
        self.assertEqual(bm[1] & 0xF8, 0)
        # Frame 0 (sb0), frame 1 (520192..524287), frame 2 (524288..528383) are used (skip=0)
        for k in range(11):
            skipped = bool((bm[k >> 3] >> (k & 7)) & 1)
            self.assertEqual(skipped, k not in {0, 1, 2}, f"frame {k}")

    def test_third_superblock_at_256gib_is_marked_used(self):
        block_size = 262144
        img_size = 256 * 1024 * 1024 * 1024 + 4096
        sb_frames = self.mod.superblock_frames(img_size, block_size)
        self.assertEqual(
            sb_frames,
            {
                65536 // block_size,
                (64 * 1024 * 1024) // block_size,
                (256 * 1024 * 1024 * 1024) // block_size,
            },
        )

    def test_fail_closed_bad_superblock_and_features(self):
        cases = [
            ("magic\t\t\t_BHRfS_M [match]", "magic\t\t\tBADMAGIC", "magic"),
            ("csum\t\t\t0x09f4eae0 [match]", "csum\t\t\t0x09f4eae0 [MISMATCH]", "csum"),
            ("num_devices\t\t1", "num_devices\t\t2", "num_devices"),
            ("log_root\t\t0", "log_root\t\t16384", "log_root"),
            ("incompat_flags\t\t0x361", "incompat_flags\t\t0x1361", "incompat_flags"),
            ("incompat_flags\t\t0x361", "incompat_flags\t\t0x2361", "incompat_flags"),
            ("incompat_flags\t\t0x361", "incompat_flags\t\t0x4361", "incompat_flags"),
            ("incompat_flags\t\t0x361", "incompat_flags\t\t0x20361", "incompat_flags"),
            ("total_bytes\t\t134217728", "total_bytes\t\t268435456", "total_bytes"),
            ("dev_item.devid\t\t1", "dev_item.devid\t\t2", "devid"),
        ]
        for old, new, expected_re in cases:
            with self.subTest(case=expected_re, new=new):
                with self.assertRaisesRegex(ValueError, expected_re):
                    self.mod.build_skip_bitmap_from_streams(
                        img_size=128 * 1024 * 1024,
                        block_size=262144,
                        super_text=VALID_SUPER.replace(old, new),
                        chunk_text=VALID_CHUNKS,
                        extent_lines=io.StringIO(VALID_EXTENTS),
                    )

    def test_fail_closed_unsupported_chunk_profiles_and_stripes(self):
        bad_chunks = [
            ("RAID1", VALID_CHUNKS.replace("type METADATA|DUP", "type METADATA|RAID1")),
            ("RAID0", VALID_CHUNKS.replace("type DATA|single", "type DATA|RAID0")),
            ("devid", VALID_CHUNKS.replace("stripe 0 devid 1 offset 2097152", "stripe 0 devid 2 offset 2097152")),
            ("stripes", VALID_CHUNKS.replace("num_stripes 2 sub_stripes 1", "num_stripes 1 sub_stripes 1")),
            ("beyond image", VALID_CHUNKS.replace("offset 29360128", "offset 130023424")),
        ]
        for label, chunk_text in bad_chunks:
            with self.subTest(label=label):
                with self.assertRaises(ValueError):
                    self.mod.build_skip_bitmap_from_streams(
                        img_size=128 * 1024 * 1024,
                        block_size=262144,
                        super_text=VALID_SUPER,
                        chunk_text=chunk_text,
                        extent_lines=io.StringIO(VALID_EXTENTS),
                    )

    def test_fail_closed_bytes_used_mismatch_and_unmapped_extent(self):
        # Missing bytes in EXTENT_TREE vs super.bytes_used
        with self.assertRaisesRegex(ValueError, "bytes_used"):
            self.mod.build_skip_bitmap_from_streams(
                img_size=128 * 1024 * 1024,
                block_size=262144,
                super_text=VALID_SUPER.replace("bytes_used\t\t40960", "bytes_used\t\t45056"),
                chunk_text=VALID_CHUNKS,
                extent_lines=io.StringIO(VALID_EXTENTS),
            )
        # Unmapped logical extent
        bad_ext = VALID_EXTENTS.replace("1048576 EXTENT_ITEM 8192", "99999744 EXTENT_ITEM 8192")
        with self.assertRaisesRegex(ValueError, "chunk"):
            self.mod.build_skip_bitmap_from_streams(
                img_size=128 * 1024 * 1024,
                block_size=262144,
                super_text=VALID_SUPER,
                chunk_text=VALID_CHUNKS,
                extent_lines=io.StringIO(bad_ext),
            )
        # Overlapping extents
        dup_ext = VALID_EXTENTS + "\titem 3 key (1048576 EXTENT_ITEM 8192) itemoff 15700 itemsize 53\n"
        with self.assertRaisesRegex(ValueError, "overlap|order"):
            self.mod.build_skip_bitmap_from_streams(
                img_size=128 * 1024 * 1024,
                block_size=262144,
                super_text=VALID_SUPER.replace("bytes_used\t\t40960", "bytes_used\t\t49152"),
                chunk_text=VALID_CHUNKS,
                extent_lines=io.StringIO(dup_ext),
            )

    def test_fail_closed_invalid_sizes(self):
        for bs in (0, 2048, 6000, 32 << 20):
            with self.subTest(block_size=bs):
                with self.assertRaisesRegex(ValueError, "block_size"):
                    self.mod.build_skip_bitmap_from_streams(
                        img_size=128 * 1024 * 1024,
                        block_size=bs,
                        super_text=VALID_SUPER,
                        chunk_text=VALID_CHUNKS,
                        extent_lines=io.StringIO(VALID_EXTENTS),
                    )
        with self.assertRaisesRegex(ValueError, "img_size"):
            self.mod.build_skip_bitmap_from_streams(
                img_size=128 * 1024 * 1024 + 512,
                block_size=262144,
                super_text=VALID_SUPER,
                chunk_text=VALID_CHUNKS,
                extent_lines=io.StringIO(VALID_EXTENTS),
            )


class DirtyLuksBtrfsEndToEndTest(unittest.TestCase):
    """Real mkfs.btrfs + btrfs-skip-map.py + omarchy-image-write on 0xA5 dirty targets."""

    @classmethod
    def setUpClass(cls):
        for tool in ("mkfs.btrfs", "btrfs", "mksquashfs", "gcc"):
            if shutil.which(tool) is None:
                raise RuntimeError(f"required test tool missing: {tool}")
        cls.tmp = Path(tempfile.mkdtemp(prefix="btrfs-skip-map-"))
        cls.tool = cls.tmp / "omarchy-image-write"
        subprocess.run(
            [
                "gcc",
                "-std=gnu11",
                "-O1",
                "-g",
                "-Wall",
                "-Wextra",
                "-Werror",
                "-fsanitize=address,undefined",
                "-pthread",
                "-o",
                str(cls.tool),
                str(IMAGE_WRITE_SRC),
                "-lzstd",
            ],
            check=True,
        )

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def _pack_sfs(self, img_path: Path, sfs_path: Path, block_size: int = 262144):
        stage = sfs_path.with_suffix(".stage")
        stage.mkdir(parents=True, exist_ok=True)
        os.link(img_path, stage / "omarchy-root.img")
        try:
            subprocess.run(
                [
                    "mksquashfs",
                    str(stage),
                    str(sfs_path),
                    "-comp",
                    "zstd",
                    "-b",
                    str(block_size),
                    "-no-fragments",
                    "-no-xattrs",
                    "-noappend",
                    "-quiet",
                ],
                check=True,
            )
        finally:
            shutil.rmtree(stage)

    def _dirty_target(self, path: Path, size: int, fill: int = 0xA5):
        chunk = bytes([fill]) * (1024 * 1024)
        with open(path, "wb") as f:
            rem = size
            while rem > 0:
                n = min(rem, len(chunk))
                f.write(chunk[:n])
                rem -= n

    def _verify_btrfs_dirty_luks(self, img_path: Path, name: str, block_size: int = 262144):
        case_dir = self.tmp / name
        case_dir.mkdir(parents=True, exist_ok=True)
        map1 = case_dir / "skip1.map"
        map2 = case_dir / "skip2.map"
        subprocess.run(["python3", str(SCRIPT), str(img_path), str(block_size), str(map1)], check=True)
        subprocess.run(["python3", str(SCRIPT), str(img_path), str(block_size), str(map2)], check=True)
        bm = map1.read_bytes()
        self.assertEqual(bm, map2.read_bytes(), "skip map must be deterministic")

        img_size = img_path.stat().st_size
        nframes = (img_size + block_size - 1) // block_size
        self.assertEqual(len(bm), (nframes + 7) // 8)

        sfs_path = case_dir / "image.sfs"
        self._pack_sfs(img_path, sfs_path, block_size)
        subprocess.run([str(self.tool), "seal", str(sfs_path), "--skip-map", str(map1)], check=True)

        target = case_dir / "target.img"
        self._dirty_target(target, img_size, 0xA5)
        res = subprocess.run(
            [str(self.tool), "write-squashfs", str(sfs_path), str(target), "4"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, res.stderr)

        # Every used frame must match img_path byte-for-byte; every skipped frame must remain 0xA5
        used_frames = 0
        skipped_frames = 0
        with open(img_path, "rb") as src, open(target, "rb") as dst:
            for k in range(nframes):
                dsize = min(block_size, img_size - k * block_size)
                sdata = src.read(dsize)
                ddata = dst.read(dsize)
                skip = bool((bm[k >> 3] >> (k & 7)) & 1)
                if skip:
                    skipped_frames += 1
                    self.assertEqual(ddata, bytes([0xA5]) * dsize, f"{name}: skipped frame {k} was overwritten")
                else:
                    used_frames += 1
                    self.assertEqual(ddata, sdata, f"{name}: used frame {k} differs from source")
        self.assertGreater(used_frames, 0)
        self.assertGreater(skipped_frames, 0)

        # Btrfs integrity + full data checksum verification on the dirty target!
        chk = subprocess.run(
            ["btrfs", "check", "--readonly", "--check-data-csum", str(target)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(chk.returncode, 0, f"{name}: btrfs check failed:\n{chk.stdout}\n{chk.stderr}")
        return sfs_path, target

    def test_allocated_zero_frames_corrupt_oblksum1_and_survive_oblksum2(self):
        # Exact regression case: uncompressed 1 MiB all-zero file and a file with
        # incompressible header + 512 KiB trailing zeros.
        src = self.tmp / "zeros-src"
        src.mkdir()
        rng = random.Random(42)
        (src / "zeros-1m.bin").write_bytes(bytes(1024 * 1024))
        (src / "mixed-zeros.bin").write_bytes(rng.randbytes(4096) + bytes(512 * 1024) + rng.randbytes(4096))
        (src / "random.bin").write_bytes(rng.randbytes(256 * 1024))
        (src / "inline.txt").write_text("omarchy inline file\n")

        img = self.tmp / "zeros.img"
        # Ensure > 64 MiB so backup superblock at 64 MiB is also present and tested!
        subprocess.run(["truncate", "-s", "80M", str(img)], check=True)
        subprocess.run(["mkfs.btrfs", "-q", "--rootdir", str(src), str(img)], check=True)

        # 1. Prove OBLKSUM1 (without --skip-map) FAILS on dirty 0xA5 target!
        sfs_v1 = self.tmp / "zeros-v1.sfs"
        self._pack_sfs(img, sfs_v1)
        subprocess.run([str(self.tool), "seal", str(sfs_v1)], check=True)
        target_v1 = self.tmp / "zeros-v1-target.img"
        self._dirty_target(target_v1, img.stat().st_size, 0xA5)
        subprocess.run([str(self.tool), "write-squashfs", str(sfs_v1), str(target_v1), "4"], check=True)
        chk_v1 = subprocess.run(
            ["btrfs", "check", "--readonly", "--check-data-csum", str(target_v1)],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(chk_v1.returncode, 0, "expected OBLKSUM1 to corrupt allocated zero frames on dirty target")
        self.assertIn("csum", (chk_v1.stdout + chk_v1.stderr).lower())

        # 2. Prove OBLKSUM2 (--skip-map) PASSES on the exact same image & dirty target!
        self._verify_btrfs_dirty_luks(img, "zeros-v2")

    def test_btrfs_layout_matrix_survives_dirty_luks(self):
        rng = random.Random(7)
        src = self.tmp / "matrix-src"
        src.mkdir()
        (src / "zeros.bin").write_bytes(bytes(768 * 1024))
        (src / "text.bin").write_bytes(b"omarchy reproducible iso\n" * 20000)
        (src / "rand.bin").write_bytes(rng.randbytes(300 * 1024))
        # Many small files to push EXTENT_TREE to level >= 1
        sub = src / "many"
        sub.mkdir()
        for i in range(600):
            (sub / f"f{i:04d}").write_bytes(rng.randbytes(4096) if i % 2 else bytes(8192))

        layouts = [
            ("default_dup", []),
            ("single_no_bgt", ["-m", "single", "-O", "^block-group-tree"]),
            ("no_skinny", ["-O", "^skinny-metadata"]),
            ("nodesize_4k", ["-n", "4096"]),
            ("nodesize_64k", ["-n", "65536"]),
            ("mixed_single", ["-M"]),
        ]
        for name, extra_args in layouts:
            with self.subTest(layout=name):
                img = self.tmp / f"{name}.img"
                subprocess.run(["truncate", "-s", "96M", str(img)], check=True)
                subprocess.run(["mkfs.btrfs", "-q", *extra_args, "--rootdir", str(src), str(img)], check=True)
                self._verify_btrfs_dirty_luks(img, name)



class FuzzAndPropertyOracleTest(unittest.TestCase):
    """Randomized property-oracle and adversarial mutation fuzzer for btrfs-skip-map.py."""

    @classmethod
    def setUpClass(cls):
        cls.mod = load_module()

    def _gen_valid_case(self, rng: random.Random):
        sectorsize = rng.choice((4096, 16384))
        nodesize = rng.choice((4096, 16384, 65536))
        if nodesize < sectorsize:
            nodesize = sectorsize
        block_size = rng.choice((4096, 8192, 16384, 65536, 262144, 1048576))
        # Mix sizes below and above 64 MiB (superblock mirror 1), plus unaligned tails
        if rng.random() < 0.35:
            img_size = 64 * 1024 * 1024 + rng.randint(1, 200) * 4096
        else:
            img_size = rng.randint(64, 4096) * 4096

        # Build 1..6 non-overlapping logical chunks with SINGLE, DUP, or mixed profiles
        n_chunks = rng.randint(1, 6)
        chunks = []
        logical_cursor = rng.randint(1, 16) * sectorsize
        for _ in range(n_chunks):
            max_len = min(img_size, 64 * nodesize)
            c_len = rng.randint(2, max(2, max_len // nodesize)) * nodesize
            if c_len > img_size:
                c_len = (img_size // sectorsize) * sectorsize
            if c_len <= 0:
                continue
            profile = rng.choice(("DATA|single", "DATA", "METADATA|DUP", "SYSTEM|DUP", "DATA|METADATA|single"))
            n_stripes = 2 if "DUP" in profile else 1
            max_off = (img_size - c_len) // sectorsize
            stripes = tuple(rng.randint(0, max_off) * sectorsize for _ in range(n_stripes))
            chunks.append((logical_cursor, c_len, profile, stripes))
            logical_cursor += c_len + rng.randint(0, 8) * sectorsize

        # Build non-overlapping extents inside those chunks + noise items/nodes
        extents = []  # (logical_start, kind, val, byte_len, stripes, c_start)
        for c_start, c_len, profile, stripes in chunks:
            pos = c_start
            c_end = c_start + c_len
            for ext_i in range(rng.randint(1, 8)):
                if pos >= c_end:
                    break
                gap = 0 if ext_i == 0 else rng.randint(0, 3) * sectorsize
                pos += gap
                if pos >= c_end:
                    break
                if "METADATA" in profile and pos + nodesize <= c_end and rng.random() < 0.6:
                    level = rng.randint(0, 7)
                    extents.append((pos, "METADATA_ITEM", level, nodesize, stripes, c_start))
                    pos += nodesize
                else:
                    max_sec = min(16, (c_end - pos) // sectorsize)
                    if max_sec <= 0:
                        break
                    elen = rng.randint(1, max_sec) * sectorsize
                    extents.append((pos, "EXTENT_ITEM", elen, elen, stripes, c_start))
                    pos += elen

        bytes_used = sum(e[3] for e in extents)
        if bytes_used > img_size:
            img_size = ((bytes_used + 4095) // 4096) * 4096
        total_bytes = rng.randint(bytes_used, img_size)
        incompat = rng.choice((0x361, 0x161, 0x371, 0x1077F))

        super_text = (
            "superblock: bytenr=65536, device=/tmp/fuzz.img\n"
            "csum\t\t\t0x12345678 [match]\n"
            "magic\t\t\t_BHRfS_M [match]\n"
            "log_root\t\t0\n"
            f"total_bytes\t\t{total_bytes}\n"
            f"bytes_used\t\t{bytes_used}\n"
            f"sectorsize\t\t{sectorsize}\n"
            f"nodesize\t\t{nodesize}\n"
            "num_devices\t\t1\n"
            f"incompat_flags\t\t{hex(incompat)}\n"
            "dev_item.devid\t\t1\n"
        )

        # Render chunk tree (randomly split across 1..2 leaves, with a decoy node header)
        chunk_lines = [
            "chunk tree",
            "node 100 level 1 items 1",
            "\tkey (FIRST_CHUNK_TREE CHUNK_ITEM 999999999) block 200 gen 1",
            "leaf 200 items 10",
            "\titem 0 key (DEV_ITEMS DEV_ITEM 1) itemoff 100 itemsize 98",
        ]
        # Shuffle chunk emission order to verify _parse_chunks sorts cleanly
        emitted_chunks = list(chunks)
        rng.shuffle(emitted_chunks)
        for idx, (c_start, c_len, profile, stripes) in enumerate(emitted_chunks, 1):
            if idx == 3:
                chunk_lines.append("leaf 201 items 10")
            chunk_lines.append(f"\titem {idx} key (FIRST_CHUNK_TREE CHUNK_ITEM {c_start}) itemoff 0 itemsize 80")
            chunk_lines.append(f"\t\tlength {c_len} owner 2 stripe_len 65536 type {profile}")
            chunk_lines.append(f"\t\tnum_stripes {len(stripes)} sub_stripes 1")
            for s_idx, s_off in enumerate(stripes):
                chunk_lines.append(f"\t\t\tstripe {s_idx} devid 1 offset {s_off}")

        # Render extent tree with decoy interior node lines + backref/block-group noise
        ext_lines = [
            "extent tree",
            "node 300 level 1 items 2",
            "\tkey (0 EXTENT_ITEM 4096) block 301 gen 1",
            "\titem 99 key (0 EXTENT_ITEM 4096) itemoff 0 itemsize 53",  # decoy inside node, MUST be ignored
            "leaf 301 items 50",
        ]
        for idx, (e_start, kind, val, _elen, _stripes, _c_start) in enumerate(extents):
            if idx > 0 and idx % 7 == 0:
                ext_lines.append(f"leaf {301 + idx} items 50")
            if idx % 3 == 0:
                ext_lines.append(f"\titem {idx} key ({e_start} BLOCK_GROUP_ITEM 8388608) itemoff 0 itemsize 24")
            ext_lines.append(f"\titem {idx} key ({e_start} {kind} {val}) itemoff 0 itemsize 53")
            ext_lines.append("\t\trefs 1 gen 6 flags DATA")
            if idx % 2 == 0:
                ext_lines.append(f"\titem {idx} key ({e_start} EXTENT_DATA_REF 12345) itemoff 0 itemsize 28")

        return img_size, block_size, super_text, "\n".join(chunk_lines) + "\n", ext_lines, extents

    def test_randomized_valid_trees_match_bruteforce_oracle(self):
        iters = int(os.environ.get("BTRFS_SKIP_MAP_FUZZ_ITERS", "500"))
        rng = random.Random(20261205)
        for _ in range(iters):
            img_size, block_size, super_text, chunk_text, ext_lines, extents = self._gen_valid_case(rng)
            bm = self.mod.build_skip_bitmap_from_streams(
                img_size=img_size,
                block_size=block_size,
                super_text=super_text,
                chunk_text=chunk_text,
                extent_lines=ext_lines,
            )
            nframes = (img_size + block_size - 1) // block_size
            self.assertEqual(len(bm), (nframes + 7) // 8)
            if nframes & 7:
                mask = (~((1 << (nframes & 7)) - 1)) & 0xFF
                self.assertEqual(bm[-1] & mask, 0)

            # Independent brute-force frame oracle: every superblock copy + every stripe of every extent
            used_oracle = set()
            for sb_off in (65536, 64 * 1024 * 1024, 256 * 1024 * 1024 * 1024):
                if sb_off < img_size:
                    sb_end = min(sb_off + 4096, img_size)
                    for f in range(sb_off // block_size, (sb_end - 1) // block_size + 1):
                        used_oracle.add(f)
            for e_start, _kind, _val, elen, stripes, c_start in extents:
                rel = e_start - c_start
                for s_off in stripes:
                    p0 = s_off + rel
                    p1 = p0 + elen
                    for f in range(p0 // block_size, (p1 - 1) // block_size + 1):
                        used_oracle.add(f)

            for k in range(nframes):
                got_skip = bool((bm[k >> 3] >> (k & 7)) & 1)
                self.assertEqual(got_skip, k not in used_oracle)

    def test_adversarial_mutation_fuzzer_never_crashes_or_silently_skips(self):
        iters = int(os.environ.get("BTRFS_SKIP_MAP_FUZZ_ITERS", "1000"))
        rng = random.Random(987654321)
        rejected = 0
        accepted = 0
        for _ in range(iters):
            img_size, block_size, super_text, chunk_text, ext_lines, _extents = self._gen_valid_case(rng)
            s_lines = super_text.splitlines()
            c_lines = chunk_text.splitlines()
            e_lines = list(ext_lines)

            kind = rng.randrange(12)
            if kind == 0:  # drop a random superblock line
                if s_lines:
                    s_lines.pop(rng.randrange(len(s_lines)))
            elif kind == 1:  # mutate incompat_flags with random bits
                bad_bit = 1 << rng.choice((7, 11, 12, 13, 14, 15, 17, 20, 31))
                s_lines = [
                    f"incompat_flags\t\t{hex(0x361 | bad_bit)}" if l.startswith("incompat_flags") else l
                    for l in s_lines
                ]
            elif kind == 2:  # perturb bytes_used
                delta = rng.choice((-4096, 4096, 1, 999999))
                s_lines = [
                    f"bytes_used\t\t{max(0, int(l.split()[1]) + delta)}" if l.startswith("bytes_used") else l
                    for l in s_lines
                ]
            elif kind == 3:  # corrupt chunk profile
                bad_prof = rng.choice(("RAID0", "RAID1", "RAID5", "RAID6", "RAID10", "RAID1C3", "DUP|single", "BOGUS"))
                c_lines = [l.replace("type DATA|single", f"type DATA|{bad_prof}").replace("type METADATA|DUP", f"type METADATA|{bad_prof}") for l in c_lines]
            elif kind == 4:  # drop or truncate chunk/extent stream
                if rng.random() < 0.5 and c_lines:
                    c_lines = c_lines[: rng.randrange(len(c_lines))]
                elif e_lines:
                    e_lines = e_lines[: rng.randrange(len(e_lines))]
            elif kind == 5:  # inject garbage lines into all three streams
                s_lines.insert(rng.randrange(len(s_lines) + 1), "\titem 0 key (abc) ???")
                c_lines.insert(rng.randrange(len(c_lines) + 1), "garbled chunk line 12345")
                e_lines.insert(rng.randrange(len(e_lines) + 1), "\titem 0 key (999999999 EXTENT_ITEM 4096) itemoff 0")
            elif kind == 6:  # corrupt METADATA_ITEM level > 7
                e_lines = [l.replace("METADATA_ITEM 0", "METADATA_ITEM 8").replace("METADATA_ITEM 1", "METADATA_ITEM 99") for l in e_lines]
            elif kind == 7:  # duplicate an extent line
                item_idxs = [i for i, l in enumerate(e_lines) if "EXTENT_ITEM" in l or "METADATA_ITEM" in l]
                if item_idxs:
                    i = rng.choice(item_idxs)
                    e_lines.insert(i + 1, e_lines[i])
            elif kind == 8:  # push stripe offset past img_size
                c_lines = [
                    l.replace("offset 0", f"offset {img_size}") if "stripe " in l else l
                    for l in c_lines
                ]
            elif kind == 9:  # set log_root or num_devices non-standard
                if rng.random() < 0.5:
                    s_lines = ["log_root\t\t65536" if l.startswith("log_root") else l for l in s_lines]
                else:
                    s_lines = ["num_devices\t\t2" if l.startswith("num_devices") else l for l in s_lines]
            elif kind == 10:  # bad img_size or block_size
                if rng.random() < 0.5:
                    img_size += rng.choice((-1, 1, 512, -img_size))
                else:
                    block_size = rng.choice((0, -4096, 2048, 12288, 32 << 20))
            else:  # non-integer value in superblock
                s_lines = ["bytes_used\t\tnotanumber" if l.startswith("bytes_used") else l for l in s_lines]

            try:
                bm = self.mod.build_skip_bitmap_from_streams(
                    img_size=img_size,
                    block_size=block_size,
                    super_text="\n".join(s_lines) + "\n",
                    chunk_text="\n".join(c_lines) + "\n",
                    extent_lines=e_lines,
                )
            except ValueError:
                rejected += 1
                continue

            accepted += 1
            nframes = (img_size + block_size - 1) // block_size
            self.assertEqual(len(bm), (nframes + 7) // 8)
            if nframes & 7:
                mask = (~((1 << (nframes & 7)) - 1)) & 0xFF
                self.assertEqual(bm[-1] & mask, 0)
            # Even when an innocuous mutation is accepted, every superblock frame MUST remain unskipped
            for sb_f in self.mod.superblock_frames(img_size, block_size):
                self.assertEqual((bm[sb_f >> 3] >> (sb_f & 7)) & 1, 0)

        self.assertGreater(rejected, iters // 2)

if __name__ == "__main__":
    unittest.main()
