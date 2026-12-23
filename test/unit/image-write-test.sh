#!/bin/bash
#
# Unit tests for builder/omarchy-image-write.c, the tool that reads the blocks
# of the squashfs the ISO ships the root image in and writes them to the target
# with parallel O_DIRECT writes at install time. It is compiled here with the
# address and undefined-behaviour sanitizers, so a memory error fails the test
# even where the output happens to come out right. image-write-race-test.sh runs
# the same tests with the thread sanitizer.
#
# The synthetic image is laid out in 256 KiB blocks, each a frame of the tool:
#   0-3   random, which mksquashfs stores uncompressed
#   4-5   zeros, which it does not store at all (sparse)
#   6-9   repeating text, compressed
#   10    8 KiB of random, the short last block

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)

pass() {
  printf 'ok - %s\n' "$1"
}

fail() {
  local description="$1"
  local detail="${2:-}"

  [[ -n $detail ]] && printf '%s\n' "$detail" >&2
  printf 'not ok - %s\n' "$description" >&2
  exit 1
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

source="$ROOT/builder/omarchy-image-write.c"
compile() {
  gcc -std=gnu11 -Wall -Wextra -Werror -pthread "$@" -lzstd ||
    fail "compiles" "needs gcc and the headers of libzstd (zstd, libzstd-dev) and xxhash (xxhash, libxxhash-dev)"
}

sanitize=${IMAGE_WRITE_SANITIZE:-address,undefined}
tool="$work/omarchy-image-write"
compile -O1 -g -fsanitize="$sanitize" -fno-sanitize-recover=all -o "$tool" "$source"
pass "compiles with -Wall -Wextra -Werror and -fsanitize=$sanitize"

if [[ $sanitize == address,undefined ]]; then
  compile -O2 -fanalyzer -c -o /dev/null "$source"
  pass "gcc -fanalyzer finds nothing"
fi

frame=$((256 * 1024))
raw="$work/raw.img"
python3 - "$raw" <<'PY'
import random, sys
rng = random.Random(1)
frame = 256 * 1024
with open(sys.argv[1], "wb") as f:
    f.write(rng.randbytes(4 * frame))
    f.write(bytes(2 * frame))
    f.write((b"omarchy " * frame)[:4 * frame])
    f.write(rng.randbytes(8192))
PY
raw_size=$(stat -c %s "$raw")

# A target of the image's size (or bigger), filled with $2.
target() {
  python3 -c 'import sys; open(sys.argv[1], "wb").write(bytes([int(sys.argv[3])]) * int(sys.argv[2]))' \
    "$1" "${3:-$raw_size}" "$2"
}

# Run the tool, capturing its exit status and stderr without tripping set -e.
run() {
  status=0
  "$tool" "$@" 2>"$work/stderr" || status=$?
}

# The raw image as the ISO ships it: the one file of a squashfs.
command -v mksquashfs >/dev/null || fail "the tests need mksquashfs (squashfs-tools)"
squashfs() { # output, mksquashfs options
  local out="$1" dir
  shift
  dir=$(mktemp -d -p "$work")
  cp "$raw" "$dir/omarchy-root.img"
  mksquashfs "$dir" "$out" -noappend -no-xattrs -quiet -no-progress "$@" >/dev/null
}
# As the ISO build does, where the tool writes such a squashfs.
seal() {
  "$tool" seal "$1" 2>"$work/stderr" || fail "seals $1" "$(cat "$work/stderr")"
}
damage() { # what, input, output, options; see image_write_images.py
  python3 "$ROOT/test/unit/image_write_images.py" "$@"
}
image="$work/image.sfs"
squashfs "$image" -comp zstd -b 256K -no-fragments
cp "$image" "$work/unsealed.sfs"
seal "$image"

# The first compressed block (frame 6, the text). Data blocks start right after
# the 96-byte superblock; frames 0-3 are stored, 256 KiB each, and 4-5 take no
# space.
text=$((96 + 4 * frame))
[[ $(od -An -tx1 -j "$text" -N 4 "$image" | tr -d ' ') == 28b52ffd ]] ||
  fail "the test squashfs has its first compressed block where expected" "$(od -An -tx1 -j "$text" -N 4 "$image")"

# --- write -----------------------------------------------------------------

for threads in 1 3 8; do
  target "$work/target" 0
  run write-squashfs "$image" "$work/target" "$threads"
  [[ $status == 0 ]] || fail "write with $threads threads succeeds" "$(cat "$work/stderr")"
  cmp -s "$work/target" "$raw" || fail "write with $threads threads reproduces the raw image"
  pass "write with $threads threads reproduces the raw image"
done

grep -q "(11 frames, 2 zero, 11 cached, 8 threads)" "$work/stderr" ||
  fail "write reports what it did" "$(cat "$work/stderr")"
pass "write reports what it did"

# The installer's progress bar reads the frames taken while the tool writes.
target "$work/target" 0
OMARCHY_IMAGE_WRITE_PROGRESS="$work/progress" run write-squashfs "$image" "$work/target" 2
[[ $status == 0 && $(cat "$work/progress" 2>/dev/null) == "11 11" ]] ||
  fail "write reports its progress to OMARCHY_IMAGE_WRITE_PROGRESS" "status $status, progress '$(cat "$work/progress" 2>/dev/null)'"
pass "write reports its progress to OMARCHY_IMAGE_WRITE_PROGRESS"

# The progress reporter must not keep the tool alive once the frames are
# written: it used to sleep out its quarter second first, every time. So the
# frames of a write with a reporter take as long as those of a write without
# one, however slow the disk under $work is. Five tries, so that a stalled
# test machine does not fail this.
frames_took() {
  sed -n 's/.* frames \([0-9.]*\) s .*/\1/p' "$work/stderr"
}

prompt=no
for _ in 1 2 3 4 5; do
  target "$work/target" 0
  run write-squashfs "$image" "$work/target" 2
  [[ $status == 0 ]] || fail "write without progress succeeds" "$(cat "$work/stderr")"
  plain=$(frames_took)

  target "$work/target" 0
  OMARCHY_IMAGE_WRITE_PROGRESS="$work/progress" run write-squashfs "$image" "$work/target" 2
  [[ $status == 0 ]] || fail "write with progress succeeds" "$(cat "$work/stderr")"
  reported=$(frames_took)

  if awk -v p="$plain" -v r="$reported" 'BEGIN { exit !(p != "" && r != "" && r - p < 0.1) }'; then
    prompt=yes
    break
  fi
done
[[ $prompt == yes ]] ||
  fail "write ends when its frames are written, not at the reporter's next sample" \
    "frames took ${reported}s with the reporter and ${plain}s without"
pass "write ends when its frames are written, not at the reporter's next sample"

# The split the installer log keeps: wall time by stage, and the workers'
# thread-seconds by activity, which cannot add up to more than the threads had.
python3 - "$work/stderr" <<'PY' || fail "write reports where its time went" "$(cat "$work/stderr")"
import re, sys
text = open(sys.argv[1]).read()
m = re.search(r"setup ([\d.]+) s, frames ([\d.]+) s \([\d.]+ GiB/s\), fsync ([\d.]+) s; "
              r"thread-seconds decoding ([\d.]+), writing ([\d.]+), skipping ([\d.]+), of ([\d.]+)$", text, re.M)
assert m, "no timing line"
decoding, writing, skipping, available = map(float, m.groups()[3:])
assert decoding + writing + skipping <= available + 0.02, m.group(0)
PY
pass "write reports where its time went"

# Frames whose bytes the page cache holds are written first, the rest after.
# The order must never change what lands on the target, and the count must
# follow the cache. On a disk-backed directory: tmpfs pages cannot be dropped.
disk=$(mktemp -d -p /var/tmp)
trap 'rm -rf "$work" "$disk"' EXIT
cp "$image" "$disk/image.sfs"
cache() {
  python3 - "${2:-$disk/image.sfs}" "$1" <<'PY'
import os, sys
fd = os.open(sys.argv[1], os.O_RDONLY)
os.fsync(fd)
os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
size = os.fstat(fd).st_size
keep = {"none": 0, "half": size // 2, "all": size}[sys.argv[2]]
os.pread(fd, keep, size - keep) if keep else None
PY
}
for state in none half all; do
  cache "$state"
  target "$work/target" 0
  run write-squashfs "$disk/image.sfs" "$work/target" 3
  [[ $status == 0 ]] || fail "write with $state of the image cached succeeds" "$(cat "$work/stderr")"
  cmp -s "$work/target" "$raw" || fail "write with $state of the image cached reproduces the raw image"
  cached=$(sed -n 's/.* \([0-9]*\) cached,.*/\1/p' "$work/stderr")
  case $state in
    none) ok=$((cached == 2)) ;; # the sparse blocks, which take no reading
    half) ok=$((cached > 2 && cached < 11)) ;;
    all) ok=$((cached == 11)) ;;
  esac
  ((ok)) || fail "with $state of the image cached, write counts $cached frames as cached" "$(cat "$work/stderr")"
  pass "with $state of the image cached, write reproduces the image and counts $cached cached"
done

# Uncached and partially cached runs also report final progress and fail cleanly
# (without deadlocking the reader/worker pool) on corrupt frames.
for state in none half; do
  cache "$state"
  target "$work/target" 0
  rm -f "$work/progress-$state"
  OMARCHY_IMAGE_WRITE_PROGRESS="$work/progress-$state" run write-squashfs "$disk/image.sfs" "$work/target" 3
  [[ $status == 0 && $(cat "$work/progress-$state" 2>/dev/null) == "11 11" ]] ||
    fail "write with $state cached reports final progress" "status $status, progress '$(cat "$work/progress-$state" 2>/dev/null)'"
  cmp -s "$work/target" "$raw" || fail "write with $state cached and progress reproduces the raw image"
done
pass "uncached and partially cached writes report final progress cleanly"

cp "$image" "$disk/corrupt.sfs"
printf '\xff' | dd of="$disk/corrupt.sfs" bs=1 seek="$text" conv=notrunc status=none
for state in none half; do
  cache "$state" "$disk/corrupt.sfs"
  target "$work/target" 0
  run write-squashfs "$disk/corrupt.sfs" "$work/target" 4
  [[ $status == 1 ]] || fail "$state-cached corrupt frame fails cleanly without hanging" "status $status: $(cat "$work/stderr")"
  grep -q "frame 6:" "$work/stderr" || fail "$state-cached corrupt frame names frame 6" "$(cat "$work/stderr")"
done
pass "cold and partial-cache corrupt frames fail cleanly without deadlocking"

# Sparse blocks are left unwritten: over a target of 170s, frames 4 and 5 keep
# the 170s and everything else is the image.
target "$work/target" 170
run write-squashfs "$image" "$work/target"
[[ $status == 0 ]] || fail "write-squashfs over a non-zero target succeeds" "$(cat "$work/stderr")"
python3 - "$work/target" "$raw" <<'PY' || fail "leaves the zero blocks unwritten"
import sys
frame = 256 * 1024
target, raw = open(sys.argv[1], "rb").read(), open(sys.argv[2], "rb").read()
assert target[4 * frame:6 * frame] == bytes([170]) * 2 * frame
assert target[:4 * frame] == raw[:4 * frame] and target[6 * frame:] == raw[6 * frame:]
PY
pass "leaves the zero blocks unwritten"

# mksquashfs -no-sparse stores the zeros as compressed blocks. They decode to
# zeros, and are skipped all the same.
squashfs "$work/no-sparse.sfs" -comp zstd -b 256K -no-fragments -no-sparse
seal "$work/no-sparse.sfs"
target "$work/target" 170
run write-squashfs "$work/no-sparse.sfs" "$work/target"
[[ $status == 0 ]] || fail "writes a squashfs that stores its zeros" "$(cat "$work/stderr")"
grep -q "(11 frames, 2 zero," "$work/stderr" || fail "counts stored zeros as zero frames" "$(cat "$work/stderr")"
[[ $(head -c $((6 * frame)) "$work/target" | tail -c $((2 * frame)) | tr -d '\252' | wc -c) == 0 ]] ||
  fail "blocks that decode to zeros are skipped, not written"
pass "blocks that decode to zeros are skipped, not written"

target "$work/big" 0 $((raw_size + 3 * frame))
run write-squashfs "$image" "$work/big"
[[ $status == 0 ]] || fail "write to a target bigger than the image succeeds" "$(cat "$work/stderr")"
cmp -s -n "$raw_size" "$work/big" "$raw" || fail "write to a bigger target puts the image at its start"
pass "write to a bigger target puts the image at its start"

# --- refusals: the target untouched ----------------------------------------

# $1: expected status (2 for an image this tool does not write, so the caller
# can fall back to dd; 1 for a target it cannot use).
untouched() {
  local want="$1"
  local description="$2"
  local file="$3"

  [[ $status == "$want" ]] || fail "$description" "exit status $status, want $want: $(cat "$work/stderr")"
  [[ $(od -An -tx1 -v "$file" | tr -d ' \n' | tr -d 'a') == "" ]] ||
    fail "$description" "the target was modified"
  pass "$description"
}

# Squashfs it does not write, refused untouched so the installer mounts it
# and uses dd instead.
# mksquashfs packs a tail into a fragment only when told to.
squashfs "$work/fragment.sfs" -comp zstd -b 256K -always-use-fragments
target "$work/target" 170
run write-squashfs "$work/fragment.sfs" "$work/target"
untouched 2 "write-squashfs refuses a file that ends in a fragment" "$work/target"
grep -q "no-fragments" "$work/stderr" || fail "says to build it with -no-fragments" "$(cat "$work/stderr")"

squashfs "$work/gzip.sfs" -comp gzip -b 256K -no-fragments
target "$work/target" 170
run write-squashfs "$work/gzip.sfs" "$work/target"
untouched 2 "write-squashfs refuses a squashfs not compressed with zstd" "$work/target"

two=$(mktemp -d -p "$work")
cp "$raw" "$two/omarchy-root.img"
cp "$raw" "$two/other.img"
mksquashfs "$two" "$work/two.sfs" -noappend -no-xattrs -quiet -no-progress -comp zstd -b 256K -no-fragments >/dev/null
target "$work/target" 170
run write-squashfs "$work/two.sfs" "$work/target"
untouched 2 "write-squashfs refuses a squashfs of more than one file" "$work/target"

target "$work/target" 170
run write-squashfs "$raw" "$work/target"
untouched 2 "write-squashfs refuses a file that is not a squashfs" "$work/target"

head -c $(( $(stat -c %s "$work/unsealed.sfs") - 4096 )) "$image" >"$work/truncated.sfs"
target "$work/target" 170
run write-squashfs "$work/truncated.sfs" "$work/target"
untouched 2 "write-squashfs refuses a truncated squashfs" "$work/target"

printf 'tiny' >"$work/tiny.sfs"
target "$work/target" 170
run write-squashfs "$work/tiny.sfs" "$work/target"
untouched 2 "write-squashfs refuses a file shorter than the superblock" "$work/target"

python3 - "$image" "$work/short-inodes.sfs" <<'PY'
import struct, sys
data = bytearray(open(sys.argv[1], "rb").read())
start = struct.unpack_from("<Q", data, 64)[0]
struct.pack_into("<Q", data, 72, start + 1)
open(sys.argv[2], "wb").write(data)
PY
target "$work/target" 170
run write-squashfs "$work/short-inodes.sfs" "$work/target"
untouched 2 "write-squashfs refuses a 1-byte inode table" "$work/target"

run write-squashfs "$work/missing.sfs" "$work/target"
untouched 2 "write-squashfs refuses a missing image" "$work/target"

# An inode that lies about where its blocks are or how big the file is.
# Built with -noI, so the inode table is stored as it is and the file's
# inode can be patched in place: from a copy whose zeros are holes, so that
# mksquashfs writes the extended inode (type 9) with 64-bit fields, as it
# does for the root image.
holes=$(mktemp -d -p "$work")
cp --reflink=never --sparse=always "$raw" "$holes/omarchy-root.img"
mksquashfs "$holes" "$work/plain-inodes.sfs" -noappend -no-xattrs -quiet -no-progress \
  -comp zstd -b 256K -no-fragments -noI >/dev/null
seal "$work/plain-inodes.sfs"
lying_inode() { # output, field offset in the inode, little-endian u64 value
  python3 - "$work/plain-inodes.sfs" "$@" <<'PY'
import struct, sys
data = bytearray(open(sys.argv[1], "rb").read())
table = struct.unpack_from("<Q", data, 64)[0]
inode = table + 2  # past the metadata block's header
assert struct.unpack_from("<H", data, table)[0] & 0x8000, "inode table is not stored"
assert struct.unpack_from("<H", data, inode)[0] == 9, "not an extended file inode"
struct.pack_into("<Q", data, inode + int(sys.argv[3]), int(sys.argv[4], 0))
open(sys.argv[2], "wb").write(data)
PY
}
target "$work/target" 0
run write-squashfs "$work/plain-inodes.sfs" "$work/target"
[[ $status == 0 ]] && cmp -s "$work/target" "$raw" || fail "write-squashfs writes a squashfs with stored inodes" "$(cat "$work/stderr")"
while IFS='|' read -r description offset value message; do
  lying_inode "$work/lying.sfs" "$offset" "$value"
  target "$work/target" 170
  run write-squashfs "$work/lying.sfs" "$work/target"
  untouched 2 "write-squashfs refuses $description" "$work/target"
  grep -qF "$message" "$work/stderr" || fail "says why it refuses $description" "$(cat "$work/stderr")"
done <<LIES
blocks that start outside the data|16|0xfffffffffffff000|outside the data
a file size beyond off_t|24|0xfffffffffffff000|not a multiple of 4096
a file size O_DIRECT cannot write|24|$((raw_size + 1))|not a multiple of 4096
a block list longer than the inode table|24|0x40000000|block list runs past the inode table
LIES

# The inode table cut short: the file's inode does not fit in it.
while IFS='|' read -r description kind size message; do
  damage short-inode "$work/plain-inodes.sfs" "$work/short-inode.sfs" "$kind" "$size"
  target "$work/target" 170
  run write-squashfs "$work/short-inode.sfs" "$work/target"
  untouched 2 "write-squashfs refuses $description" "$work/target"
  grep -qF "$message" "$work/stderr" || fail "says why it refuses $description" "$(cat "$work/stderr")"
done <<'SHORT'
an extended inode cut short|9|40|short inode
a basic inode cut short|2|20|short inode
an inode table shorter than any inode|9|10|empty inode table
SHORT

target "$work/small" 170 $((raw_size - 4096))
run write-squashfs "$image" "$work/small"
untouched 1 "write-squashfs fails on a target smaller than the image, without writing" "$work/small"

run write-squashfs "$image" "$work/missing-target"
[[ $status == 1 && ! -e $work/missing-target ]] || fail "fails on a missing target without creating it" "status $status"
pass "fails on a missing target without creating it"

for args in "" "write-squashfs" "write-squashfs $image" "write-squashfs $image $work/target 0" "write-squashfs $image $work/target 65" "write-squashfs $image $work/target 4x" "write-squashfs $image $work/target 4294967297" "unpack $image $work/target" "seal" "seal $image $image"; do
  # shellcheck disable=SC2086
  run $args
  [[ $status == 2 ]] || fail "refuses bad arguments: '$args'" "status $status"
done
pass "refuses bad arguments"

# One bit of a block's data flipped, as a stick that reads it wrong the second
# time would: the write fails with status 1 and names the block. Nothing else
# would notice in a stored block, or in most of a compressed one.
flipped() { # output, offset
  python3 - "$image" "$1" "$2" <<'PY'
import sys
data = bytearray(open(sys.argv[1], "rb").read())
data[int(sys.argv[3])] ^= 1
open(sys.argv[2], "wb").write(data)
PY
}
for block in "0 stored 5096" "6 compressed $((text + 20))"; do
  read -r number kind offset <<<"$block"
  flipped "$disk/flipped.sfs" "$offset"
  for state in none all; do
    cache "$state" "$disk/flipped.sfs"
    target "$work/target" 0
    run write-squashfs "$disk/flipped.sfs" "$work/target" 3
    [[ $status == 1 ]] || fail "a flipped bit in a $kind block fails the write, $state cached" "status $status: $(cat "$work/stderr")"
    grep -q "frame $number: the install medium returned bad data" "$work/stderr" ||
      fail "names the $kind block" "$(cat "$work/stderr")"
  done
  pass "a flipped bit in a $kind block fails the write and names the block"
done

# --- seal --------------------------------------------------------------------
# The checksums go after the squashfs, which still reads as one, and each is
# what an independent XXH64 says of its block.

target "$work/target" 170
run write-squashfs "$work/unsealed.sfs" "$work/target"
untouched 2 "write-squashfs refuses a squashfs without block checksums" "$work/target"

(( $(stat -c %s "$image") % 4096 == 0 )) || fail "a sealed image is whole 4096-byte sectors"
cmp -s -n "$(stat -c %s "$work/unsealed.sfs")" "$image" "$work/unsealed.sfs" || fail "sealing changes nothing but the end"
unsquashfs -quiet -no-progress -dest "$work/unsquashed" "$image" >/dev/null && cmp -s "$work/unsquashed/omarchy-root.img" "$raw" ||
  fail "a sealed image is still a squashfs"
first=$(dd if="$image" bs=1 skip=96 count="$frame" status=none | xxhsum -H64 | cut -d' ' -f1)
[[ $(tail -c $((8 + 11 * 8)) "$image" | head -c 8 | od -An -tx8 --endian=little | tr -d ' ') == "$first" ]] ||
  fail "a block's checksum is its XXH64" "$first"
pass "sealing appends the blocks' XXH64 to a squashfs that still reads as one"

before=$(sha256sum <"$image")
run seal "$image"
[[ $status == 2 && $(sha256sum <"$image") == "$before" ]] || fail "refuses to seal an image twice" "status $status"
run seal "$raw"
[[ $status == 2 ]] || fail "refuses to seal what is not a squashfs" "status $status"
pass "refuses to seal an image twice, or one it would not write"

cp "$image" "$work/bad-sum.sfs"
printf '\xff\xff' | dd of="$work/bad-sum.sfs" bs=1 seek=$(( $(stat -c %s "$image") - 8 - 11 * 8 )) conv=notrunc status=none
target "$work/target" 0
run write-squashfs "$work/bad-sum.sfs" "$work/target" 1
[[ $status == 1 ]] || fail "a damaged checksum fails the write" "status $status: $(cat "$work/stderr")"
pass "a damaged checksum fails the write"

# A block that was bad before it was sealed: its checksum is right, so only
# decoding it can tell.
while IFS='|' read -r contents message; do
  damage bad-block "$work/unsealed.sfs" "$work/bad-block.sfs" "$text" "$contents"
  seal "$work/bad-block.sfs"
  target "$work/target" 0
  run write-squashfs "$work/bad-block.sfs" "$work/target" 3
  [[ $status == 1 ]] && grep -q "frame 6: $message" "$work/stderr" ||
    fail "a block sealed bad ($contents) fails the write" "status $status: $(cat "$work/stderr")"
  pass "a block sealed bad ($contents) fails the write"
done <<'BAD'
zeros|Unknown frame descriptor
short|decoded to the wrong size
BAD

# --- skip map (OBLKSUM2) -----------------------------------------------------
# With --skip-map, write-squashfs skips only frames marked in the bitmap and
# writes every other frame, including allocated all-zero frames (both sparse
# csize==0 and compressed all-zero frames).

# 11 frames -> 2 bitmap bytes: skip frame 5 (sparse zero) and frame 6 (compressed
# text), but keep frame 4 (sparse zero, allocated) and all other frames.
# Bitmask: (1 << 5) | (1 << 6) = 0x60 in byte 0, 0x00 in byte 1.
printf '\x60\x00' >"$work/skip.map"
cp "$work/unsealed.sfs" "$work/skip.sfs"
run seal "$work/skip.sfs" --skip-map "$work/skip.map"
[[ $status == 0 ]] || fail "seals an image with --skip-map" "$(cat "$work/stderr")"
(( $(stat -c %s "$work/skip.sfs") % 4096 == 0 )) || fail "an OBLKSUM2 image is whole 4096-byte sectors"
unsquashfs -quiet -no-progress -dest "$work/unsquashed-v2" "$work/skip.sfs" >/dev/null &&
  cmp -s "$work/unsquashed-v2/omarchy-root.img" "$raw" ||
  fail "an OBLKSUM2 image is still a squashfs"

# Build the expected target image: raw everywhere except frames 5 and 6 remain 0xAA.
cp "$raw" "$work/expected-skip"
python3 -c 'import sys; f = open(sys.argv[1], "r+b"); f.seek(5 * int(sys.argv[2])); f.write(b"\xaa" * 2 * int(sys.argv[2]))' \
  "$work/expected-skip" "$frame"

for threads in 1 3 8; do
  target "$work/target" 170
  run write-squashfs "$work/skip.sfs" "$work/target" "$threads"
  [[ $status == 0 ]] || fail "OBLKSUM2 write with $threads threads succeeds" "$(cat "$work/stderr")"
  cmp -s "$work/target" "$work/expected-skip" ||
    fail "OBLKSUM2 write with $threads threads writes allocated zeros and skips mapped frames"
done
grep -q "(11 frames, 2 zero, 11 cached, 8 threads)" "$work/stderr" ||
  fail "OBLKSUM2 reports skipped frames" "$(cat "$work/stderr")"
pass "OBLKSUM2 writes allocated sparse zero frames and leaves skipped frames untouched"

# Cold (uncached) path with OBLKSUM2: serialize_reads=1 still skips frame 6
# without reading or dropping past it, and writes allocated sparse zero frame 4.
cp "$work/skip.sfs" "$disk/skip.sfs"
cache none "$disk/skip.sfs"
target "$work/target" 170
run write-squashfs "$disk/skip.sfs" "$work/target" 3
[[ $status == 0 ]] && cmp -s "$work/target" "$work/expected-skip" ||
  fail "OBLKSUM2 cold write honors the skip map" "status $status: $(cat "$work/stderr")"
pass "OBLKSUM2 cold write honors the skip map"

# Compressed all-zero frame (csize > 0 via -no-sparse) with skip=0 MUST overwrite
# 0xAA on target (proving the all_zero() heuristic is disabled under OBLKSUM2).
squashfs "$work/nosparse-skip.sfs" -comp zstd -b 256K -no-fragments -no-sparse
run seal "$work/nosparse-skip.sfs" --skip-map "$work/skip.map"
[[ $status == 0 ]] || fail "seals a -no-sparse image with --skip-map" "$(cat "$work/stderr")"
target "$work/target" 170
run write-squashfs "$work/nosparse-skip.sfs" "$work/target" 3
[[ $status == 0 ]] && cmp -s "$work/target" "$work/expected-skip" ||
  fail "OBLKSUM2 writes allocated compressed all-zero frames onto a dirty target" "status $status: $(cat "$work/stderr")"
pass "OBLKSUM2 writes allocated compressed all-zero frames onto a dirty target"

# Seal refusals for --skip-map (all exit 2, leaving image untouched).
before=$(sha256sum <"$work/skip.sfs")
run seal "$work/skip.sfs"
[[ $status == 2 && $(sha256sum <"$work/skip.sfs") == "$before" ]] ||
  fail "refuses to re-seal an OBLKSUM2 image" "status $status"
run seal "$work/skip.sfs" --skip-map "$work/skip.map"
[[ $status == 2 && $(sha256sum <"$work/skip.sfs") == "$before" ]] ||
  fail "refuses to re-seal an OBLKSUM2 image with --skip-map" "status $status"
before_v1=$(sha256sum <"$image")
run seal "$image" --skip-map "$work/skip.map"
[[ $status == 2 && $(sha256sum <"$image") == "$before_v1" ]] ||
  fail "refuses to re-seal an OBLKSUM1 image with --skip-map" "status $status"

cp "$work/unsealed.sfs" "$work/bad-seal.sfs"
before_unsealed=$(sha256sum <"$work/bad-seal.sfs")
run seal "$work/bad-seal.sfs" --skip-map "$work/no-such-map"
[[ $status == 2 && $(sha256sum <"$work/bad-seal.sfs") == "$before_unsealed" ]] ||
  fail "refuses missing skip map" "status $status"
run seal "$work/bad-seal.sfs" --skip-map "$work"
[[ $status == 2 && $(sha256sum <"$work/bad-seal.sfs") == "$before_unsealed" ]] ||
  fail "refuses non-regular skip map" "status $status"
printf '\x00' >"$work/short.map"
run seal "$work/bad-seal.sfs" --skip-map "$work/short.map"
[[ $status == 2 && $(sha256sum <"$work/bad-seal.sfs") == "$before_unsealed" ]] ||
  fail "refuses short skip map" "status $status"
printf '\x00\x00\x00' >"$work/long.map"
run seal "$work/bad-seal.sfs" --skip-map "$work/long.map"
[[ $status == 2 && $(sha256sum <"$work/bad-seal.sfs") == "$before_unsealed" ]] ||
  fail "refuses oversized skip map" "status $status"
printf '\x60\x80' >"$work/trailing.map"
run seal "$work/bad-seal.sfs" --skip-map "$work/trailing.map"
[[ $status == 2 && $(sha256sum <"$work/bad-seal.sfs") == "$before_unsealed" ]] ||
  fail "refuses skip map with non-zero trailing bits" "status $status"
run seal "$work/bad-seal.sfs" --bogus "$work/skip.map"
[[ $status == 2 && $(sha256sum <"$work/bad-seal.sfs") == "$before_unsealed" ]] ||
  fail "refuses unknown seal flag" "status $status"
pass "seal --skip-map refuses bad maps, trailing bits, and double-sealing"

# Corrupted OBLKSUM2 skip-map checksums must fail (exit 1, not REFUSED/2, so
# the installer does not fall back to dd) before touching target.
# Layout from EOF: [bm: 2B][bm_sum: 8B][sums: 11*8B][magic: 8B] = 106 bytes.
skip_size=$(stat -c %s "$work/skip.sfs")
cp "$work/skip.sfs" "$work/bad-bm.sfs"
printf '\x61' | dd of="$work/bad-bm.sfs" bs=1 seek=$((skip_size - 106)) conv=notrunc status=none
target "$work/target" 170
run write-squashfs "$work/bad-bm.sfs" "$work/target" 1
grep -q "skip map checksum mismatch" "$work/stderr" || fail "reports skip map checksum mismatch" "$(cat "$work/stderr")"
untouched 1 "fails on a corrupted skip bitmap before touching target" "$work/target"

cp "$work/skip.sfs" "$work/bad-bmsum.sfs"
printf '\xff' | dd of="$work/bad-bmsum.sfs" bs=1 seek=$((skip_size - 104)) conv=notrunc status=none
target "$work/target" 170
run write-squashfs "$work/bad-bmsum.sfs" "$work/target" 1
grep -q "skip map checksum mismatch" "$work/stderr" || fail "reports bm_sum mismatch" "$(cat "$work/stderr")"
untouched 1 "fails on a corrupted skip map checksum before touching target" "$work/target"

# Valid XXH64 over a bitmap that has an unused trailing bit set must still be refused.
cp "$work/skip.sfs" "$work/bad-trail.sfs"
printf '\x60\x80' | dd of="$work/bad-trail.sfs" bs=1 seek=$((skip_size - 106)) conv=notrunc status=none
trail_sum=$(printf '\x60\x80' | xxhsum -H64 | cut -d' ' -f1)
python3 -c 'import sys; f = open(sys.argv[1], "r+b"); f.seek(int(sys.argv[2])); f.write(int(sys.argv[3], 16).to_bytes(8, "little")); f.close()' \
  "$work/bad-trail.sfs" "$((skip_size - 104))" "$trail_sum"
target "$work/target" 170
run write-squashfs "$work/bad-trail.sfs" "$work/target" 1
grep -q "unused trailing bits" "$work/stderr" || fail "reports unused trailing bits" "$(cat "$work/stderr")"
untouched 2 "refuses an OBLKSUM2 image with unused trailing bits set" "$work/target"

# --- faults ------------------------------------------------------------------
# What a bad drive or stick does to the tool, injected by a preloaded library
# (image-write-faults.c). Built without the sanitizers, whose own preload does
# not stack with it, so the race test has nothing to add here.

[[ $sanitize == address,undefined ]] || exit 0

plain="$work/omarchy-image-write-plain"
compile -O1 -g -o "$plain" "$source"
compile -O1 -shared -fPIC -o "$work/faults.so" "$ROOT/test/unit/image-write-faults.c"

# $1: the fault. Runs on a cold image when $2 is "none", so the serialized
# reads take it, and on a cached one when it is "all". The target is filled with
# $3, zeros if not given, and written with $4 threads, 3 if not given.
faulted() {
  cache "$2" "$disk/image.sfs"
  target "$work/target" "${3:-0}"
  status=0
  FAULT="$1" LD_PRELOAD="$work/faults.so" timeout 30 "$plain" write-squashfs "$disk/image.sfs" "$work/target" "${4:-3}" \
    2>"$work/stderr" || status=$?
}

for state in none all; do
  for fault in "pread 1 EINTR" "pread 1 short" "pwrite 1 EINTR" "pwrite 1 short"; do
    faulted "$fault" "$state"
    [[ $status == 0 ]] && cmp -s "$work/target" "$raw" ||
      fail "'$fault' with $state cached is retried" "status $status: $(cat "$work/stderr")"
  done
  pass "interrupted and short reads and writes are retried, with $state of the image cached"

  while IFS='|' read -r fault message; do
    faulted "$fault" "$state"
    [[ $status == 1 ]] && grep -q "$message" "$work/stderr" && [[ $(wc -l <"$work/stderr") == 1 ]] ||
      fail "'$fault' with $state cached fails with one message: $message" "status $status: $(cat "$work/stderr")"
  done <<'FAULTS'
pread 1 EIO|frame [0-9]*: read at byte [0-9]*: Input/output error
pread 1 zero|frame [0-9]*: read at byte [0-9]*: Input/output error
pwrite 1 EIO|write at byte [0-9]*: Input/output error
pwrite 1 ENOSPC|write at byte [0-9]*: No space left on device
pwrite 1 zero|write at byte [0-9]*: Input/output error
fsync 0 EIO|Input/output error
pthread_create 0 EAGAIN|cannot start a thread
FAULTS
  pass "a failed read, write, sync or thread fails the write and says which, with $state of the image cached"
done

# With the progress reporter running, which ends when every worker that started
# is done.
OMARCHY_IMAGE_WRITE_PROGRESS="$work/progress-threads" faulted "pthread_create 1 EAGAIN" all
[[ $status == 0 ]] && grep -q "1 threads)" "$work/stderr" && cmp -s "$work/target" "$raw" &&
  [[ $(cat "$work/progress-threads") == "11 11" ]] ||
  fail "writes with the threads that start" "status $status: $(cat "$work/stderr")"
pass "writes with the threads that start"

# A read error on the stick while the image is mapped arrives as SIGBUS: here,
# from a mapping longer than the file. Nothing is written, and status 2 lets the
# caller write the image another way.
faulted "fstat 0 grow" all 170
grep -q "read error on the image" "$work/stderr" || fail "says the image could not be read" "$(cat "$work/stderr")"
untouched 2 "a read error on the mapped image leaves the target untouched" "$work/target"

faulted "mincore 0 ENOMEM" all
[[ $status == 0 ]] && cmp -s "$work/target" "$raw" && grep -q " 0 cached," "$work/stderr" ||
  fail "writes when the page cache cannot be asked" "status $status: $(cat "$work/stderr")"
pass "writes when the page cache cannot be asked"

# Every allocation fails once. The write may do without it, refuse before it
# wrote anything, or fail, and says so in one message. One thread, so that no
# other writes the frames of one that could not start.
declare -A ends=([0]=0 [1]=0 [2]=0)
for ((i = 0; i < 30; i++)); do
  faulted "alloc $i" all 170 1
  case $status in
    0) cmp -s -n $((4 * frame)) "$work/target" "$raw" && cmp -s -i $((6 * frame)) "$work/target" "$raw" ||
      fail "a write without allocation $i is whole" ;;
    1 | 2) [[ $(wc -l <"$work/stderr") == 1 ]] || fail "says once that allocation $i failed" "$(cat "$work/stderr")" ;;
    *) fail "ends cleanly without allocation $i" "status $status: $(cat "$work/stderr")" ;;
  esac
  ((ends[$status] += 1))
  if ((status == 2)); then
    ((ends[1] == 0)) || fail "refuses only before it starts to write" "allocation $i: $(cat "$work/stderr")"
    untouched 2 "writes nothing without allocation $i" "$work/target" >/dev/null
  fi
done
((status == 0 && ends[1] > 0 && ends[2] > 0)) ||
  fail "every allocation failed once" "statuses: 0 ${ends[0]}, 1 ${ends[1]}, 2 ${ends[2]}; the last was $status"
pass "a failed allocation refuses or fails the write (${ends[2]} refused, ${ends[1]} failed)"

cp "$work/unsealed.sfs" "$work/full.sfs"
status=0
FAULT="pwrite 0 ENOSPC" LD_PRELOAD="$work/faults.so" "$plain" seal "$work/full.sfs" 2>"$work/stderr" || status=$?
[[ $status == 1 ]] && grep -q "No space left on device" "$work/stderr" && cmp -s "$work/full.sfs" "$work/unsealed.sfs" ||
  fail "a seal that cannot be written fails" "status $status: $(cat "$work/stderr")"
pass "a seal that cannot be written fails"

# Full fault-injection matrix on OBLKSUM2 ($disk/skip.sfs: frame 4 is an
# allocated sparse zero block, frame 5 is skipped sparse, frame 6 is skipped
# compressed).
faulted_v2() {
  cache "$2" "$disk/skip.sfs"
  target "$work/target" "${3:-170}"
  status=0
  FAULT="$1" LD_PRELOAD="$work/faults.so" timeout 30 "$plain" write-squashfs "$disk/skip.sfs" "$work/target" "${4:-3}" \
    2>"$work/stderr" || status=$?
}

for state in none all; do
  for fault in "pread 1 EINTR" "pread 1 short" "pwrite 1 EINTR" "pwrite 1 short"; do
    faulted_v2 "$fault" "$state"
    [[ $status == 0 ]] && cmp -s "$work/target" "$work/expected-skip" ||
      fail "OBLKSUM2 '$fault' with $state cached is retried" "status $status: $(cat "$work/stderr")"
  done
  pass "OBLKSUM2 retries interrupted and short reads and writes with $state cached"

  while IFS='|' read -r fault message; do
    faulted_v2 "$fault" "$state"
    [[ $status == 1 ]] && grep -q "$message" "$work/stderr" && [[ $(wc -l <"$work/stderr") == 1 ]] ||
      fail "OBLKSUM2 '$fault' with $state cached fails with one message: $message" "status $status: $(cat "$work/stderr")"
  done <<'FAULTS_V2'
pread 1 EIO|frame [0-9]*: read at byte [0-9]*: Input/output error
pread 1 zero|frame [0-9]*: read at byte [0-9]*: Input/output error
pwrite 1 EIO|write at byte [0-9]*: Input/output error
pwrite 1 ENOSPC|write at byte [0-9]*: No space left on device
pwrite 1 zero|write at byte [0-9]*: Input/output error
fsync 0 EIO|Input/output error
pthread_create 0 EAGAIN|cannot start a thread
FAULTS_V2
  pass "OBLKSUM2 fails cleanly on read, write, sync, or thread errors with $state cached"
done

# Hit the allocated sparse-zero frame 4 (csize==0, skip==0) directly with 1
# thread so pwrite #4 writes frame 4 at byte 1048576.
for fault in "pwrite 4 EINTR" "pwrite 4 short"; do
  faulted_v2 "$fault" all 170 1
  [[ $status == 0 ]] && cmp -s "$work/target" "$work/expected-skip" ||
    fail "OBLKSUM2 allocated sparse-zero '$fault' is retried" "status $status: $(cat "$work/stderr")"
done
for fault in "pwrite 4 EIO" "pwrite 4 ENOSPC" "pwrite 4 zero"; do
  faulted_v2 "$fault" all 170 1
  [[ $status == 1 ]] && grep -q "write at byte $((4 * frame)):" "$work/stderr" && [[ $(wc -l <"$work/stderr") == 1 ]] ||
    fail "OBLKSUM2 allocated sparse-zero '$fault' fails with one message" "status $status: $(cat "$work/stderr")"
done
pass "OBLKSUM2 retries or fails cleanly on allocated sparse-zero frame writes"

# SIGBUS on an OBLKSUM2 mapped image leaves the target untouched with status 2.
faulted_v2 "fstat 0 grow" all 170
grep -q "read error on the image" "$work/stderr" || fail "OBLKSUM2 reports SIGBUS read error" "$(cat "$work/stderr")"
untouched 2 "OBLKSUM2 SIGBUS on the mapped image leaves the target untouched" "$work/target"

faulted_v2 "mincore 0 ENOMEM" all 170
[[ $status == 0 ]] && cmp -s "$work/target" "$work/expected-skip" && grep -q " 0 cached," "$work/stderr" ||
  fail "OBLKSUM2 writes when mincore fails" "status $status: $(cat "$work/stderr")"
pass "OBLKSUM2 writes when mincore fails"

# Every allocation fails once under OBLKSUM2 (1 thread, 0xAA target).
declare -A ends_v2=([0]=0 [1]=0 [2]=0)
for ((i = 0; i < 30; i++)); do
  faulted_v2 "alloc $i" all 170 1
  case $status in
    0) cmp -s "$work/target" "$work/expected-skip" ||
      fail "OBLKSUM2 write without allocation $i matches expected-skip" ;;
    1 | 2) [[ $(wc -l <"$work/stderr") == 1 ]] ||
      fail "OBLKSUM2 says once that allocation $i failed" "$(cat "$work/stderr")" ;;
    *) fail "OBLKSUM2 ends cleanly without allocation $i" "status $status: $(cat "$work/stderr")" ;;
  esac
  ((ends_v2[$status] += 1))
  if ((status == 2)); then
    ((ends_v2[1] == 0)) || fail "OBLKSUM2 refuses only before it starts to write" "allocation $i: $(cat "$work/stderr")"
    untouched 2 "OBLKSUM2 writes nothing without allocation $i" "$work/target" >/dev/null
  fi
done
((status == 0 && ends_v2[1] > 0 && ends_v2[2] > 0)) ||
  fail "OBLKSUM2 every allocation failed once" "statuses: 0 ${ends_v2[0]}, 1 ${ends_v2[1]}, 2 ${ends_v2[2]}; last $status"
pass "OBLKSUM2 handles every failed allocation (${ends_v2[2]} refused, ${ends_v2[1]} failed)"

# Skipped frames (including csize > 0 compressed/stored blocks) perform zero preads.
printf '\xff\x07' >"$work/all-skip.map"
cp "$work/unsealed.sfs" "$disk/all-skip.sfs"
"$plain" seal "$disk/all-skip.sfs" --skip-map "$work/all-skip.map" 2>"$work/stderr" ||
  fail "seals all-skip.sfs" "$(cat "$work/stderr")"
cache none "$disk/all-skip.sfs"
target "$work/target" 170
status=0
FAULT="pread 0 EIO" LD_PRELOAD="$work/faults.so" timeout 30 "$plain" write-squashfs "$disk/all-skip.sfs" "$work/target" 3 \
  2>"$work/stderr" || status=$?
untouched 0 "OBLKSUM2 performs zero pread calls for skipped frames" "$work/target"

# Partly cached OBLKSUM2 drops the image from the page cache cleanly.
FAULT_LOG="$work/half-drops-v2" faulted_v2 "" half 170
[[ $status == 0 ]] && cmp -s "$work/target" "$work/expected-skip" &&
  [[ $(tail -n +2 "$work/half-drops-v2" | uniq) == $'pwrite\ndrop 0 0\npwrite\ndrop 0 0\nfsync' ]] ||
  fail "OBLKSUM2 partly cached write drops page cache cleanly" "status $status: $(uniq "$work/half-drops-v2")"
pass "OBLKSUM2 partly cached write drops the image from the cache"

# Fault injection on seal --skip-map (pread retries/errors, pwrite ENOSPC, alloc failures).
for fault in "pread 0 EINTR" "pread 0 short"; do
  cp "$work/unsealed.sfs" "$work/retry-seal-v2.sfs"
  status=0
  FAULT="$fault" LD_PRELOAD="$work/faults.so" "$plain" seal "$work/retry-seal-v2.sfs" --skip-map "$work/skip.map" \
    2>"$work/stderr" || status=$?
  [[ $status == 0 ]] && cmp -s "$work/retry-seal-v2.sfs" "$work/skip.sfs" ||
    fail "seal --skip-map retries '$fault'" "status $status: $(cat "$work/stderr")"
done
for fault in "pread 0 EIO" "pread 0 zero"; do
  cp "$work/unsealed.sfs" "$work/bad-pread-v2.sfs"
  status=0
  FAULT="$fault" LD_PRELOAD="$work/faults.so" "$plain" seal "$work/bad-pread-v2.sfs" --skip-map "$work/skip.map" \
    2>"$work/stderr" || status=$?
  [[ $status == 2 ]] && cmp -s "$work/bad-pread-v2.sfs" "$work/unsealed.sfs" ||
    fail "seal --skip-map refuses on '$fault' without touching image" "status $status: $(cat "$work/stderr")"
done
cp "$work/unsealed.sfs" "$work/full-v2.sfs"
status=0
FAULT="pwrite 0 ENOSPC" LD_PRELOAD="$work/faults.so" "$plain" seal "$work/full-v2.sfs" --skip-map "$work/skip.map" \
  2>"$work/stderr" || status=$?
[[ $status == 1 ]] && grep -q "No space left on device" "$work/stderr" && cmp -s "$work/full-v2.sfs" "$work/unsealed.sfs" ||
  fail "a skip-map seal that cannot be written fails" "status $status: $(cat "$work/stderr")"
for ((i = 0; i < 10; i++)); do
  cp "$work/unsealed.sfs" "$work/oom-seal-v2.sfs"
  status=0
  FAULT="alloc $i" LD_PRELOAD="$work/faults.so" "$plain" seal "$work/oom-seal-v2.sfs" --skip-map "$work/skip.map" \
    2>"$work/stderr" || status=$?
  case $status in
    0) cmp -s "$work/oom-seal-v2.sfs" "$work/skip.sfs" || fail "seal --skip-map without alloc $i matches" ;;
    1 | 2) cmp -s "$work/oom-seal-v2.sfs" "$work/unsealed.sfs" || fail "failed seal --skip-map alloc $i leaves image untouched" ;;
    *) fail "seal --skip-map handles alloc $i cleanly" "status $status: $(cat "$work/stderr")" ;;
  esac
done
pass "seal --skip-map handles pread, ENOSPC, and allocation faults cleanly"

# The uncached reads drop the pages behind them every 16 MiB, and never a page
# still to be read, so a machine that cannot hold the image does not fill its
# memory.
mkdir "$work/long"
python3 -c 'import random, sys; open(sys.argv[1], "wb").write(random.Random(2).randbytes(40 << 20))' "$work/long/omarchy-root.img"
mksquashfs "$work/long" "$disk/long.sfs" -noappend -no-xattrs -quiet -no-progress -comp zstd -b 1M -no-fragments -noD >/dev/null
seal "$disk/long.sfs"
cache none "$disk/long.sfs"
target "$work/long.target" 0 $((40 << 20))
status=0
FAULT_LOG="$work/drops" LD_PRELOAD="$work/faults.so" "$plain" write-squashfs "$disk/long.sfs" "$work/long.target" 4 \
  2>"$work/stderr" || status=$?
[[ $status == 0 ]] && cmp -s "$work/long.target" "$work/long/omarchy-root.img" ||
  fail "writes an image of more than one drop window" "status $status: $(cat "$work/stderr")"
[[ $(grep "^drop .* [1-9]" "$work/drops") == $'drop 0 16777216\ndrop 16777216 16777216' ]] ||
  fail "uncached reads drop the pages behind them" "$(grep "^drop" "$work/drops")"
pass "uncached reads drop the pages behind them"

# With part of the image cached, all of it is dropped after the cached frames
# and again at the end. Not checked by what stays in the cache: readahead still
# in flight at the last drop stays, and that is a quarter of this image.
FAULT_LOG="$work/half-drops" faulted "" half
[[ $status == 0 && $(tail -n +2 "$work/half-drops" | uniq) == $'pwrite\ndrop 0 0\npwrite\ndrop 0 0\nfsync' ]] ||
  fail "a partly cached write drops the image from the cache" "status $status: $(uniq "$work/half-drops")"
pass "a partly cached write drops the image from the cache"

# On a partly cached image (e.g. after boot verification on 2 GiB RAM), stage 1
# must disable readahead and walk cached frames newest-first (descending) so it
# does not snowplow its own warm page cache from the oldest LRU edge. Stage 2
# then re-enables sequential readahead and streams uncached frames ascending.
# Uncached runs (cached_frames == 0) arm sequential readahead before stage 2
# without RANDOM; fully cached runs stay ascending with no fadvise calls.
rm -f "$work/trace-half" "$work/trace-all" "$work/trace-cold"
FAULT_TRACE="$work/trace-half" faulted "" half 0 1
[[ $status == 0 ]] && cmp -s "$work/target" "$raw" ||
  fail "traced partly cached write succeeds" "status $status: $(cat "$work/stderr")"
FAULT_TRACE="$work/trace-all" faulted "" all 0 1
[[ $status == 0 ]] && cmp -s "$work/target" "$raw" ||
  fail "traced fully cached write succeeds" "status $status: $(cat "$work/stderr")"
FAULT_TRACE="$work/trace-cold" faulted "mincore 0 ENOMEM" all 0 1
[[ $status == 0 ]] && cmp -s "$work/target" "$raw" ||
  fail "traced uncached write succeeds" "status $status: $(cat "$work/stderr")"
awk '
  /^fadvise RANDOM$/     { if (stage != 0) exit 1; stage = 1; next }
  /^fadvise DONTNEED$/   {
    if (stage == 1 && s1 >= 2) { stage = 2; next }
    if (stage == 3 && s2 >= 2) { stage = 4; next }
    exit 1
  }
  /^fadvise SEQUENTIAL$/ { if (stage != 2) exit 1; stage = 3; next }
  /^pread / {
    off = $2 + 0
    if (stage == 1) { if (s1 > 0 && off >= prev1) exit 1; prev1 = off; s1++; next }
    if (stage == 3) { if (s2 > 0 && off <= prev2) exit 1; prev2 = off; s2++; next }
    exit 1
  }
  END { if (stage != 4) exit 1 }
' "$work/trace-half" || fail "partly cached stage 1 reads newest-first without sequential readahead" "$(cat "$work/trace-half")"
awk '
  /^fadvise / { exit 1 }
  /^pread /   { off = $2 + 0; if (n > 0 && off <= prev) exit 1; prev = off; n++; next }
  END { if (n < 2) exit 1 }
' "$work/trace-all" || fail "fully cached write stays ascending with no fadvise calls" "$(cat "$work/trace-all")"
awk '
  /^fadvise RANDOM$/     { exit 1 }
  /^fadvise SEQUENTIAL$/ { if (stage != 0) exit 1; stage = 1; next }
  /^fadvise DONTNEED$/   { if (stage != 1 || n < 2) exit 1; stage = 2; next }
  /^pread /              { if (stage != 1) exit 1; off = $2 + 0; if (n > 0 && off <= prev) exit 1; prev = off; n++; next }
  END { if (stage != 2) exit 1 }
' "$work/trace-cold" || fail "uncached write arms sequential readahead before ascending reads" "$(cat "$work/trace-cold")"
pass "partly cached stage 1 reads newest-first without sequential readahead"

# The drive has the data before the tool says so: the target is opened past the
# page cache and for this tool alone, and synced once every write is done.
faulted_log="$work/calls"
FAULT_LOG="$faulted_log" faulted "" all
[[ $status == 0 ]] || fail "writes with the calls recorded" "$(cat "$work/stderr")"
[[ $(head -n 1 "$faulted_log") == "open O_DIRECT O_EXCL" ]] ||
  fail "opens the target O_DIRECT and O_EXCL" "$(cat "$faulted_log")"
[[ $(grep -c '^fsync$' "$faulted_log") == 1 && $(tail -n 1 "$faulted_log") == fsync ]] ||
  fail "syncs the target after the last write" "$(cat "$faulted_log")"
pass "opens the target O_DIRECT and O_EXCL, and syncs it after the last write"

if grep -q "^drop" "$faulted_log"; then
  fail "a fully cached write leaves the page cache alone" "$(grep "^drop" "$faulted_log")"
fi
pass "a fully cached write leaves the page cache alone"

# Default worker count floors at 4 threads (to overlap O_DIRECT writes and
# serialized source reads on 1-2 core machines) and caps at 16, while an
# explicit thread argument still overrides the default.
cache all "$disk/image.sfs"
while IFS=' ' read -r ncpus want; do
  target "$work/target" 0
  status=0
  FAULT_NCPUS="$ncpus" LD_PRELOAD="$work/faults.so" timeout 30     "$plain" write-squashfs "$disk/image.sfs" "$work/target" 2>"$work/stderr" || status=$?
  [[ $status == 0 ]] && cmp -s "$work/target" "$raw" && grep -q ", $want threads)" "$work/stderr" ||
    fail "default thread count for $ncpus CPUs is $want" "status $status: $(cat "$work/stderr")"
done <<'NCPUS'
1 4
2 4
4 4
8 8
32 16
NCPUS
for explicit in 1 2; do
  target "$work/target" 0
  status=0
  FAULT_NCPUS=2 LD_PRELOAD="$work/faults.so" timeout 30     "$plain" write-squashfs "$disk/image.sfs" "$work/target" "$explicit" 2>"$work/stderr" || status=$?
  [[ $status == 0 ]] && cmp -s "$work/target" "$raw" && grep -q ", $explicit threads)" "$work/stderr" ||
    fail "explicit $explicit threads overrides the default floor" "status $status: $(cat "$work/stderr")"
done
pass "default thread count floors at 4 and caps at 16, and explicit counts override it"

# --- fuzz ----------------------------------------------------------------------
# The parser on mutated images (image-write-fuzz.c): small ones, with 4 KiB
# blocks, so that a run takes microseconds.

compile -O1 -g -fsanitize="$sanitize" -fno-sanitize-recover=all -o "$work/fuzz" "$ROOT/test/unit/image-write-fuzz.c"
small="$work/small-image"
mkdir -p "$small"
python3 - "$small/omarchy-root.img" <<'PY'
import random, sys
rng = random.Random(1)
open(sys.argv[1], "wb").write(rng.randbytes(16384) + bytes(8192) + b"omarchy " * 2048 + rng.randbytes(4096))
PY
fuzz_image() { # output, mksquashfs options; no times or owners, so every run mutates the same bytes
  mksquashfs "$small" "$@" -noappend -no-xattrs -quiet -no-progress -comp zstd -b 4K -no-fragments \
    -all-root -mkfs-time 0 -all-time 0 >/dev/null
}
fuzz_image "$work/fuzz-a.sfs"
fuzz_image "$work/fuzz-b.sfs" -noI -no-sparse
cp "$work/fuzz-a.sfs" "$work/fuzz-c.sfs"
cp "$work/fuzz-b.sfs" "$work/fuzz-d.sfs"
seal "$work/fuzz-a.sfs"
seal "$work/fuzz-b.sfs"
printf '\x60\x00' >"$work/fuzz-skip.map"
"$tool" seal "$work/fuzz-c.sfs" --skip-map "$work/fuzz-skip.map" 2>"$work/stderr" ||
  fail "seals fuzz-c.sfs with --skip-map" "$(cat "$work/stderr")"
"$tool" seal "$work/fuzz-d.sfs" --skip-map "$work/fuzz-skip.map" 2>"$work/stderr" ||
  fail "seals fuzz-d.sfs with --skip-map" "$(cat "$work/stderr")"
fuzzed=$(timeout 120 "$work/fuzz" 100000 "$work/fuzz-a.sfs" "$work/fuzz-b.sfs" "$work/fuzz-c.sfs" "$work/fuzz-d.sfs" 2>&1) ||
  fail "the parser refuses or places every mutated squashfs" "$fuzzed"
pass "the parser refuses or places 100,000 mutated squashfs images ($fuzzed)"
