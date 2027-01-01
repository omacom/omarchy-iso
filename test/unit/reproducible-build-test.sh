#!/bin/bash
#
# Guard the reproducible ISO build invariants without running a full ISO build:
# environment forwarding, SOURCE_DATE_EPOCH validation, deterministic offline
# mirror databases and recompressed packages, timestamp-free boot menu PNGs,
# deterministic hardware layer tarballs, and the mkarchiso anchor contract.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

for tool in repo-add zstd magick bsdtar tar gzip python3; do
  command -v "$tool" >/dev/null || fail "missing required tool: $tool"
done

EPOCH=1700000000

# 1. bin/omarchy-iso-make forwards TZ=UTC, LC_ALL=C.UTF-8, and SOURCE_DATE_EPOCH when set.
mkdir -p "$work/repo/bin" "$work/repo/configs" "$work/repo/release" "$work/stubs" "$work/home"
cp "$ROOT/bin/omarchy-iso-make" "$work/repo/bin/"
cp "$ROOT/configs/profiledef.sh" "$work/repo/configs/"
cat >"$work/stubs/git" <<'STUB'
#!/bin/bash
exit 0
STUB
printf '#!/bin/bash\necho "podman version"\n' >"$work/stubs/docker"
printf '#!/bin/bash\nexec "$@"\n' >"$work/stubs/sudo"
cat >"$work/stubs/podman" <<'STUB'
#!/bin/bash
[[ $1 == run ]] || exit 1
printf '%s\n' "$@" >"$TEST_PODMAN_LOG"
printf 'fake iso\n' >"$TEST_RELEASE/omarchy-test-x86_64.iso"
STUB
chmod +x "$work/stubs"/*

export TEST_PODMAN_LOG="$work/podman.log" TEST_RELEASE="$work/repo/release"
(cd "$work/repo" && env -u SOURCE_DATE_EPOCH PATH="$work/stubs:$PATH" HOME="$work/home" \
  "$work/repo/bin/omarchy-iso-make" --keep-pkg-cache --no-boot-offer) >/dev/null
grep -qxF 'TZ=UTC' "$TEST_PODMAN_LOG" || fail "omarchy-iso-make did not pass TZ=UTC"
grep -qxF 'LC_ALL=C.UTF-8' "$TEST_PODMAN_LOG" || fail "omarchy-iso-make did not pass LC_ALL=C.UTF-8"
if grep -q '^SOURCE_DATE_EPOCH=' "$TEST_PODMAN_LOG"; then
  fail "omarchy-iso-make passed SOURCE_DATE_EPOCH when unset"
fi

rm -f "$TEST_RELEASE"/*.iso
(cd "$work/repo" && SOURCE_DATE_EPOCH="$EPOCH" PATH="$work/stubs:$PATH" HOME="$work/home" \
  "$work/repo/bin/omarchy-iso-make" --keep-pkg-cache --no-boot-offer) >/dev/null
grep -qxF "SOURCE_DATE_EPOCH=$EPOCH" "$TEST_PODMAN_LOG" ||
  fail "omarchy-iso-make did not forward SOURCE_DATE_EPOCH=$EPOCH"
echo "ok - omarchy-iso-make forwards TZ, LC_ALL, and SOURCE_DATE_EPOCH"

# 2. builder/build-iso.sh rejects invalid SOURCE_DATE_EPOCH immediately.
if SOURCE_DATE_EPOCH=not-a-timestamp bash "$ROOT/builder/build-iso.sh" >"$work/bad-epoch.out" 2>&1; then
  fail "build-iso.sh accepted non-numeric SOURCE_DATE_EPOCH"
fi
grep -Fq 'SOURCE_DATE_EPOCH must be a non-negative integer' "$work/bad-epoch.out" ||
  fail "build-iso.sh gave unexpected error for invalid SOURCE_DATE_EPOCH"
echo "ok - build-iso.sh validates SOURCE_DATE_EPOCH"

# 3. builder/index-offline-mirror.sh produces deterministic gzip-timestamp-free DBs
# across differing input file mtimes.
make_pkg() {
  local out_dir=$1 name=$2 mtime=$3
  shift 3
  local stage="$work/stage-$name-$mtime"
  rm -rf "$stage"
  mkdir -p "$stage/usr/share/$name"
  python3 - "$stage/usr/share/$name/blob.bin" <<'PY'
import sys
chunk = bytes((i * 31 + (i >> 3)) & 0xFF for i in range(4096))
block = chunk * 8
with open(sys.argv[1], "wb") as f:
    f.write(block + b"SEP" * 200 + block)
PY
  printf 'pkgname = %s\npkgver = 1.0-1\npkgdesc = fixture\narch = any\nsize = 66000\n' "$name" >"$stage/.PKGINFO"
  find "$stage" -exec touch -d "@$mtime" {} +
  tar --sort=name --mtime="@$EPOCH" --owner=0 --group=0 --numeric-owner \
    -cf - -C "$stage" .PKGINFO usr | zstd -q "$@" -o "$out_dir/$name-1.0-1-any.pkg.tar.zst"
  touch -d "@$mtime" "$out_dir/$name-1.0-1-any.pkg.tar.zst"
}

mkdir -p "$work/m1" "$work/m2"
make_pkg "$work/m1" alpha 1700000100 -3
make_pkg "$work/m1" bravo 1700000100 -1 --long=25
cp "$work/m1"/*.pkg.tar.zst "$work/m2/"
touch -d '@1700009999' "$work/m2"/*.pkg.tar.zst

SOURCE_DATE_EPOCH="$EPOCH" bash "$ROOT/builder/index-offline-mirror.sh" "$work/m1" 2 >/dev/null
SOURCE_DATE_EPOCH="$EPOCH" bash "$ROOT/builder/index-offline-mirror.sh" "$work/m2" 2 >/dev/null

for kind in db files; do
  cmp -s "$work/m1/offline.$kind.tar.gz" "$work/m2/offline.$kind.tar.gz" ||
    fail "index-offline-mirror.sh offline.$kind.tar.gz differed across runs"
  [[ $(stat -c %Y "$work/m1/offline.$kind.tar.gz") == "$EPOCH" ]] ||
    fail "index-offline-mirror.sh did not clamp offline.$kind.tar.gz mtime to $EPOCH"
  python3 - "$work/m1/offline.$kind.tar.gz" "$EPOCH" <<'PY'
import sys, tarfile
path, epoch = sys.argv[1], int(sys.argv[2])
with open(path, "rb") as f:
    hdr = f.read(10)
assert hdr[:2] == b"\x1f\x8b", f"not gzip: {path}"
assert hdr[4:8] == b"\x00\x00\x00\x00", f"non-zero gzip mtime in {path}: {hdr[4:8]!r}"
with tarfile.open(path, "r:gz") as tf:
    names = [m.name for m in tf.getmembers()]
    assert names == sorted(names), f"unsorted tar members in {path}: {names}"
    for m in tf.getmembers():
        assert m.mtime == epoch, f"unclamped mtime {m.mtime} != {epoch} for {m.name}"
        assert m.uid == 0 and m.gid == 0, f"non-zero owner {m.uid}:{m.gid} for {m.name}"
PY
done
echo "ok - index-offline-mirror.sh produces deterministic offline.db and offline.files"

# 4. builder/recompress-offline-mirror.sh uses identical zstd framing across
# thread counts (no threads > 1 split dropping -B64M/--zstd=overlapLog=8) and
# canonically repacks offline.db/files after repo-add.
python3 - "$ROOT/builder/recompress-offline-mirror.sh" <<'PY'
import ast, re, sys
src = open(sys.argv[1], encoding="utf-8").read()
py = re.search(r"python3 - .*?<<'PY'\n(.*?)\nPY", src, re.S).group(1)
tree = ast.parse(py)
fn = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "process_one")
assigns = [
    n for n in ast.walk(fn)
    if isinstance(n, ast.Assign)
    and any(isinstance(t, ast.Name) and t.id == "zstd_args" for t in n.targets)
]
assert len(assigns) == 1, f"process_one must define one uniform zstd_args (found {len(assigns)})"
elts = [c.value for c in assigns[0].value.elts if isinstance(c, ast.Constant)]
assert "-B64M" in elts and "--zstd=overlapLog=8" in elts, \
    f"zstd_args missing uniform framing flags: {elts}"
PY

SOURCE_DATE_EPOCH="$EPOCH" OMARCHY_FAST_COMPRESSION=0 \
  bash "$ROOT/builder/recompress-offline-mirror.sh" "$work/m1" >/dev/null
python3 - "$work/m1/offline.db.tar.gz" "$work/m1/offline.files.tar.gz" "$EPOCH" <<'PY'
import sys, tarfile
epoch = int(sys.argv[3])
import os
for path in sys.argv[1:3]:
    assert int(os.stat(path).st_mtime) == epoch, f"unclamped file mtime on {path}"
    with open(path, "rb") as f:
        assert f.read(10)[4:8] == b"\x00\x00\x00\x00", f"non-zero gzip mtime in {path}"
    with tarfile.open(path, "r:gz") as tf:
        names = [m.name for m in tf.getmembers()]
        assert names == sorted(names), f"unsorted tar members in {path}"
        for m in tf.getmembers():
            assert m.mtime == epoch, f"unclamped mtime {m.mtime} != {epoch} in {path}:{m.name}"
PY
echo "ok - recompress-offline-mirror.sh uses uniform zstd framing and canonical DB repack"

# 5. builder/boot-menu-theme.sh emits timestamp-free PNGs across differing input mtimes.
mkdir -p "$work/logo1/usr/share/plymouth/themes/omarchy" "$work/logo2/usr/share/plymouth/themes/omarchy"
magick -size 16x8 xc:'#a8cd76' PNG32:"$work/logo1/usr/share/plymouth/themes/omarchy/logo.png"
cp "$work/logo1/usr/share/plymouth/themes/omarchy/logo.png" "$work/logo2/usr/share/plymouth/themes/omarchy/logo.png"
touch -d '@1700000100' "$work/logo1/usr/share/plymouth/themes/omarchy/logo.png"
touch -d '@1700009999' "$work/logo2/usr/share/plymouth/themes/omarchy/logo.png"
bsdtar -czf "$work/settings1.pkg.tar.gz" -C "$work/logo1" usr
bsdtar -czf "$work/settings2.pkg.tar.gz" -C "$work/logo2" usr

# shellcheck source=builder/boot-menu-theme.sh
source "$ROOT/builder/boot-menu-theme.sh"
build_syslinux_splash "$work/splash1.png" "$work/settings1.pkg.tar.gz"
build_syslinux_splash "$work/splash2.png" "$work/settings2.pkg.tar.gz"
cmp -s "$work/splash1.png" "$work/splash2.png" ||
  fail "build_syslinux_splash produced different PNGs for differing input mtimes"
python3 - "$work/splash1.png" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
assert b"date:create" not in data and b"date:modify" not in data and b"tIME" not in data, \
    "PNG contains embedded timestamp metadata"
PY
echo "ok - boot-menu-theme.sh writes deterministic timestamp-free PNGs"

# 6. builder/build-root-image.sh write_layer() clamps mtimes and sorts tar members.
mkdir -p "$work/layer1/etc" "$work/layer2/etc"
printf 'a\n' >"$work/layer1/etc/a"
printf 'b\n' >"$work/layer1/etc/b"
cp -a "$work/layer1/etc"/* "$work/layer2/etc/"
touch -d '@1700000100' "$work/layer1/etc" "$work/layer1/etc/a" "$work/layer1/etc/b"
touch -d '@1700009999' "$work/layer2/etc" "$work/layer2/etc/a" "$work/layer2/etc/b"
(
  eval "$(sed -n '/^layer_path() {$/,/^}$/p' "$ROOT/builder/build-root-image.sh")"
  eval "$(sed -n '/^write_layer() {$/,/^}$/p' "$ROOT/builder/build-root-image.sh")"
  export SOURCE_DATE_EPOCH="$EPOCH"
  export OMARCHY_FAST_COMPRESSION=1
  export output="$work/out1/omarchy-root.sfs"
  mkdir -p "$work/out1"
  write_layer "$work/layer1" test >/dev/null
  export output="$work/out2/omarchy-root.sfs"
  mkdir -p "$work/out2"
  write_layer "$work/layer2" test >/dev/null
)
cmp -s "$work/out1/omarchy-layer.test.tar.zst" "$work/out2/omarchy-layer.test.tar.zst" ||
  fail "write_layer produced different archives for differing mtimes"
echo "ok - write_layer produces deterministic layer tarballs"

# 7. archiso submodule preserves the _build_iso_image anchor patched by build-iso.sh.
if [[ -f "$ROOT/archiso/archiso/mkarchiso" ]]; then
  [[ $(grep -cFx '    _msg_info "Creating ISO image..."' "$ROOT/archiso/archiso/mkarchiso") == 1 ]] ||
    fail "archiso submodule mkarchiso is missing _build_iso_image anchor"
  echo "ok - archiso submodule _build_iso_image anchor present"
fi

# 8. builder/build-root-image.sh builds the root Btrfs image offline via
# mkfs.btrfs --rootdir --shrink with a deterministic UUIDv5 (root_image_uuid)
# and DETERMINISTIC_SEED=1, and build-iso.sh probes/patches mkfs.btrfs for
# reproducible --subvol support.
grep -qF -- '--rootdir "$stage_parent" --shrink --subvol "rw:$IMAGE_SUBVOLUME" --compress "$IMAGE_COMPRESS"' "$ROOT/builder/build-root-image.sh" ||
  fail "build-root-image.sh must populate the root image offline with mkfs.btrfs --rootdir --shrink"
grep -qF 'SOURCE_DATE_EPOCH="$mkfs_epoch" DETERMINISTIC_SEED=1 "$mkfs_btrfs" "${mkfs_args[@]}" "$backing"' "$ROOT/builder/build-root-image.sh" ||
  fail "build-root-image.sh must pass SOURCE_DATE_EPOCH=mkfs_epoch and DETERMINISTIC_SEED=1 to mkfs.btrfs"
grep -qF 'ensure_reproducible_mkfs_btrfs' "$ROOT/builder/build-iso.sh" ||
  fail "build-iso.sh must run ensure_reproducible_mkfs_btrfs"
[[ -s "$ROOT/builder/btrfs-progs-v7.3-reproducible-subvol.patch" ]] ||
  fail "missing builder/btrfs-progs-v7.3-reproducible-subvol.patch"
[[ -s "$ROOT/builder/btrfs-progs-v7.3-parallel-zstd.patch" ]] ||
  fail "missing builder/btrfs-progs-v7.3-parallel-zstd.patch"
grep -qF 'lseek(fd, 0, SEEK_HOLE)' "$ROOT/builder/btrfs-progs-v7.3-parallel-zstd.patch" ||
  fail "parallel zstd patch must check SEEK_HOLE before pread on non-inline files"
grep -qF 'fallocate -l 2M' "$ROOT/builder/build-iso.sh" ||
  fail "mkfs_btrfs_subvol_reproducible must probe fallocate unwritten extents"
grep -qF 'taskset -c ' "$ROOT/builder/build-iso.sh" ||
  fail "mkfs_btrfs_subvol_reproducible must compare 1-CPU serial against multi-CPU parallel"
mkdir -p "$work/uuid-a/var/lib/pacman/local/foo-1.0-1" "$work/uuid-a/var/lib/pacman/local/bar-2.0-1"
mkdir -p "$work/uuid-b/var/lib/pacman/local/bar-2.0-1" "$work/uuid-b/var/lib/pacman/local/foo-1.0-1"
mkdir -p "$work/uuid-c/var/lib/pacman/local/foo-1.0-2" "$work/uuid-c/var/lib/pacman/local/bar-2.0-1"
(
  fn_body=$(sed -n '/^root_image_uuid() {$/,/^}$/p' "$ROOT/builder/build-root-image.sh")
  [[ -n $fn_body ]] || exit 1
  eval "$fn_body"
  u1=$(SOURCE_DATE_EPOCH="$EPOCH" root_image_uuid "$work/uuid-a")
  u2=$(SOURCE_DATE_EPOCH="$EPOCH" root_image_uuid "$work/uuid-b")
  u3=$(SOURCE_DATE_EPOCH="$EPOCH" root_image_uuid "$work/uuid-c")
  u4=$(SOURCE_DATE_EPOCH=$((EPOCH + 1)) root_image_uuid "$work/uuid-a")
  [[ $u1 =~ ^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]] || exit 2
  [[ $u1 == "$u2" ]] || exit 3
  [[ $u1 != "$u3" ]] || exit 4
  [[ $u1 != "$u4" ]] || exit 5
) || fail "root_image_uuid did not produce deterministic distinct UUIDv5 values"
mkdir -p "$work/epoch-old" "$work/epoch-new"
printf 'old\n' >"$work/epoch-old/a"
printf 'pkg\n' >"$work/epoch-new/a"
touch -d '@1699999000' "$work/epoch-old/a" "$work/epoch-old"
touch -d '@1700000500' "$work/epoch-new/a"
touch -d '@1700000000' "$work/epoch-new"
(
  fn_body=$(sed -n '/^mkfs_root_epoch() {$/,/^}$/p' "$ROOT/builder/build-root-image.sh")
  [[ -n $fn_body ]] || exit 1
  eval "$fn_body"
  [[ $(SOURCE_DATE_EPOCH="$EPOCH" mkfs_root_epoch "$work/epoch-old") == "$EPOCH" ]] || exit 2
  [[ $(SOURCE_DATE_EPOCH="$EPOCH" mkfs_root_epoch "$work/epoch-new") == 1700000500 ]] || exit 3
) || fail "mkfs_root_epoch did not preserve packaged mtimes newer than SOURCE_DATE_EPOCH"
echo "ok - build-root-image.sh uses offline mkfs.btrfs --rootdir with deterministic UUIDv5 and epoch"

# 9. builder/build-root-image.sh rebuild_icon_caches() force-rebuilds every
# icon theme cache with index.theme and skips directories without one.
grep -qF 'rebuild_icon_caches "$root"' "$ROOT/builder/build-root-image.sh" ||
  fail "build-root-image.sh must call rebuild_icon_caches on \$root"
mkdir -p "$work/ic-root/usr/bin" \
  "$work/ic-root/usr/share/icons/hicolor" \
  "$work/ic-root/usr/share/icons/Adwaita" \
  "$work/ic-root/usr/share/icons/empty-no-index"
printf '#!/bin/bash\n' >"$work/ic-root/usr/bin/gtk-update-icon-cache"
chmod +x "$work/ic-root/usr/bin/gtk-update-icon-cache"
printf '[Icon Theme]\nName=Hicolor\n' >"$work/ic-root/usr/share/icons/hicolor/index.theme"
printf '[Icon Theme]\nName=Adwaita\n' >"$work/ic-root/usr/share/icons/Adwaita/index.theme"
cat >"$work/stubs/arch-chroot" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$TEST_ICON_LOG"
STUB
chmod +x "$work/stubs/arch-chroot"
export TEST_ICON_LOG="$work/icon-cache.log"
: >"$TEST_ICON_LOG"
(
  fn_body=$(sed -n '/^rebuild_icon_caches() {$/,/^}$/p' "$ROOT/builder/build-root-image.sh")
  [[ -n $fn_body ]] || exit 1
  eval "$fn_body"
  PATH="$work/stubs:$PATH" rebuild_icon_caches "$work/ic-root"
) || fail "rebuild_icon_caches failed or is missing"
grep -qxF "$work/ic-root gtk-update-icon-cache -q -f /usr/share/icons/hicolor" "$TEST_ICON_LOG" ||
  fail "rebuild_icon_caches did not force-rebuild hicolor"
grep -qxF "$work/ic-root gtk-update-icon-cache -q -f /usr/share/icons/Adwaita" "$TEST_ICON_LOG" ||
  fail "rebuild_icon_caches did not force-rebuild Adwaita"
! grep -q 'empty-no-index' "$TEST_ICON_LOG" ||
  fail "rebuild_icon_caches should skip directories without index.theme"
echo "ok - rebuild_icon_caches force-rebuilds icon theme caches"

# 10. builder/build-root-image.sh clamp_root_mtimes() clamps entries written
# during the build to SOURCE_DATE_EPOCH while preserving packaged file mtimes.
grep -qF 'clamp_root_mtimes "$stage" "$build_start_epoch"' "$ROOT/builder/build-root-image.sh" ||
  fail "build-root-image.sh must call clamp_root_mtimes with build_start_epoch before shrinking"
mkdir -p "$work/clamp/sub"
printf 'old\n' >"$work/clamp/old.txt"
printf 'pkg\n' >"$work/clamp/pkg.txt"
printf 'new\n' >"$work/clamp/sub/new.txt"
ln -s new.txt "$work/clamp/sub/link"
touch -h -m -d '@1600000000' "$work/clamp/old.txt"
touch -h -m -d '@1750000000' "$work/clamp/pkg.txt"
touch -h -m -d '@1800000000' "$work/clamp/sub/new.txt" "$work/clamp/sub/link" "$work/clamp/sub" "$work/clamp"
(
  fn_body=$(sed -n '/^clamp_root_mtimes() {$/,/^}$/p' "$ROOT/builder/build-root-image.sh")
  [[ -n $fn_body ]] || exit 1
  eval "$fn_body"
  (unset SOURCE_DATE_EPOCH; clamp_root_mtimes "$work/clamp" 1790000000)
  [[ $(stat -c %Y "$work/clamp/sub/new.txt") == 1800000000 ]] || exit 2
  SOURCE_DATE_EPOCH="$EPOCH" clamp_root_mtimes "$work/clamp" 1790000000
) || fail "clamp_root_mtimes failed or is missing"
[[ $(stat -c %Y "$work/clamp/old.txt") == 1600000000 ]] ||
  fail "clamp_root_mtimes altered mtime older than SOURCE_DATE_EPOCH"
[[ $(stat -c %Y "$work/clamp/pkg.txt") == 1750000000 ]] ||
  fail "clamp_root_mtimes altered packaged mtime older than build_start"
for p in "$work/clamp" "$work/clamp/sub" "$work/clamp/sub/new.txt" "$work/clamp/sub/link"; do
  [[ $(stat -c %Y "$p") == "$EPOCH" ]] ||
    fail "clamp_root_mtimes did not clamp $p to $EPOCH (got $(stat -c %Y "$p"))"
done
echo "ok - clamp_root_mtimes clamps build-time root mtimes without altering packaged files"

# 11. customize_airootfs.sh removes per-host NVMe identifiers (/etc/nvme/hostnqn
# derives from the build host's DMI product_uuid).
grep -qF '/etc/nvme/hostnqn' "$ROOT/configs/airootfs/root/customize_airootfs.sh" ||
  fail "customize_airootfs.sh must remove /etc/nvme/hostnqn"
echo "ok - customize_airootfs.sh strips per-host /etc/nvme/hostnqn"

# 12. mkfs.btrfs --rootdir --shrink --subvol --compress preserves hardlinks,
# symlinks, permissions (including setuid), mtimes, and xattrs.
if command -v mkfs.btrfs >/dev/null && command -v btrfs >/dev/null; then
  rm -rf "$work/meta-root" "$work/meta.img"
  mkdir -p "$work/meta-root/omarchy-root/dir"
  printf 'payload\n' >"$work/meta-root/omarchy-root/dir/a.txt"
  chmod 0755 "$work/meta-root/omarchy-root/dir/a.txt"
  ln "$work/meta-root/omarchy-root/dir/a.txt" "$work/meta-root/omarchy-root/dir/a-hard.txt"
  ln -s a.txt "$work/meta-root/omarchy-root/dir/a-sym.txt"
  printf 'suid\n' >"$work/meta-root/omarchy-root/dir/suid"
  chmod 4755 "$work/meta-root/omarchy-root/dir/suid"
  touch -h -d '@1699999000' "$work/meta-root/omarchy-root/dir/a.txt" \
    "$work/meta-root/omarchy-root/dir/a-sym.txt" "$work/meta-root/omarchy-root/dir/suid"
  has_xattr=0
  if python3 -c 'import os, sys; os.setxattr(sys.argv[1], "user.omarchy", b"test")' \
      "$work/meta-root/omarchy-root/dir/a.txt" 2>/dev/null; then
    has_xattr=1
  fi
  : >"$work/meta.img"
  SOURCE_DATE_EPOCH="$EPOCH" DETERMINISTIC_SEED=1 mkfs.btrfs -q -f -L omarchy-root-image \
    -U 00000000-0000-5000-8000-000000000002 \
    --rootdir "$work/meta-root" --shrink --subvol rw:omarchy-root --compress zstd:1 "$work/meta.img"
  tree_dump=$(btrfs inspect-internal dump-tree "$work/meta.img")
  grep -qF 'name: omarchy-root' <<<"$tree_dump" || fail "mkfs.btrfs --rootdir did not create omarchy-root subvolume"
  grep -qF 'mode 100755 links 2' <<<"$tree_dump" || fail "mkfs.btrfs --rootdir did not preserve hardlink nlink=2 and mode 0755"
  grep -qF 'mode 104755 links 1' <<<"$tree_dump" || fail "mkfs.btrfs --rootdir did not preserve setuid mode 4755"
  grep -qF 'mode 120777 links 1' <<<"$tree_dump" || fail "mkfs.btrfs --rootdir did not preserve symlink"
  grep -qF 'mtime 1699999000.0' <<<"$tree_dump" || fail "mkfs.btrfs --rootdir did not preserve packaged mtime"
  if (( has_xattr )); then
    grep -qF 'name: user.omarchy' <<<"$tree_dump" || fail "mkfs.btrfs --rootdir did not preserve xattr"
  fi
  echo "ok - mkfs.btrfs --rootdir preserves subvolume, hardlinks, symlinks, modes, mtimes, and xattrs"
fi

# 13. Squashfs, dedup-airootfs, and hardware-layer tarballs exclude host xattrs
# (XFS trusted.SGI_ACL_* and SELinux security.selinux) while preserving
# security.capability and trusted.overlay.opaque.
sed "s|/usr/bin/mksquashfs|echo|; s|^  bash .*dedup-airootfs.*|  :|" \
  "$ROOT/builder/mksquashfs-shim/mksquashfs" >"$work/shim-mksquashfs"
mkdir -p "$work/xattr-check/airootfs"
shim_cmd=$(OMARCHY_ROOT_IMAGE=x bash "$work/shim-mksquashfs" "$work/xattr-check/airootfs" "$work/xattr-check/out.sfs")
[[ $shim_cmd == *" -xattrs-exclude "* ]] || fail "mksquashfs-shim did not pass -xattrs-exclude"
shim_regex=${shim_cmd##* -xattrs-exclude }
shim_regex=${shim_regex%% *}
try_regex=$(sed -n "s/.*-xattrs-exclude '\([^']*\)'.*/\1/p" "$ROOT/builder/build-try-layer.sh" | head -n1)
[[ -n $try_regex ]] || fail "build-try-layer.sh did not pass -xattrs-exclude"

for rx in "$shim_regex" "$try_regex"; do
  for x in system.posix_acl_access system.posix_acl_default trusted.SGI_ACL_FILE trusted.SGI_ACL_DEFAULT security.selinux; do
    grep -Eq "$rx" <<<"$x" || fail "regex '$rx' failed to exclude $x"
  done
  for x in security.capability trusted.overlay.opaque security.selinux_extra; do
    grep -Eq "$rx" <<<"$x" && fail "regex '$rx' wrongly excluded $x"
  done
done
for x in trusted.overlay.origin trusted.overlay.uuid trusted.overlay.impure; do
  grep -Eq "$try_regex" <<<"$x" || fail "build-try-layer.sh regex '$try_regex' failed to exclude $x"
done
grep -Eq "$try_regex" <<<"trusted.overlay.origin2" && fail "build-try-layer.sh regex '$try_regex' was not anchored"

if command -v mksquashfs >/dev/null; then
  printf 'ok\n' >"$work/xattr-check/airootfs/file"
  mksquashfs "$work/xattr-check/airootfs" "$work/xattr-check/shim.sfs" -noappend -quiet -xattrs-exclude "$shim_regex" >/dev/null ||
    fail "mksquashfs rejected mksquashfs-shim regex: $shim_regex"
  mksquashfs "$work/xattr-check/airootfs" "$work/xattr-check/try.sfs" -noappend -quiet -xattrs-exclude "$try_regex" >/dev/null ||
    fail "mksquashfs rejected build-try-layer.sh regex: $try_regex"
fi

grep -qF -- "--xattrs-exclude='trusted.SGI_ACL_*'" "$ROOT/builder/build-root-image.sh" ||
  fail "build-root-image.sh hardware-layer tar must exclude trusted.SGI_ACL_*"
grep -qF -- "--xattrs-exclude='security.selinux'" "$ROOT/builder/build-root-image.sh" ||
  fail "build-root-image.sh hardware-layer tar must exclude security.selinux"
grep -qF 'trusted.SGI_ACL_' "$ROOT/builder/dedup-airootfs.sh" ||
  fail "dedup-airootfs.sh xattrs() must ignore trusted.SGI_ACL_*"
grep -qF 'security.selinux' "$ROOT/builder/dedup-airootfs.sh" ||
  fail "dedup-airootfs.sh xattrs() must ignore security.selinux"
echo "ok - squashfs, dedup-airootfs, and hardware-layer tarballs exclude XFS and SELinux host xattrs"

# 14. build-iso.sh patches mkarchiso's unsorted readdir() paths (modalias.gz
# and efiboot.img mcopy -s) so multi-kernel x86_64 ISOs match across XFS and ext4.
grep -qF 'patch --batch --forward --fuzz=0 "$mkarchiso_command" </builder/archiso-reproducible-order.patch' "$ROOT/builder/build-iso.sh" ||
  fail "build-iso.sh must apply archiso-reproducible-order.patch"
cat >"$work/mkarchiso-v92" <<'EOF'
_f_modalias() {
    if [[ -e "${isofs_dir}/boot/syslinux/hdt.c32" ]]; then
        install -d -m 0755 -- "${isofs_dir}/boot/syslinux/hdt"
        if [[ -e "${pacstrap_dir}/usr/share/hwdata/pci.ids" ]]; then
            gzip -cn9 "${pacstrap_dir}/usr/share/hwdata/pci.ids" > \
                "${isofs_dir}/boot/syslinux/hdt/pciids.gz"
        fi
        find "${pacstrap_dir}/usr/lib/modules" -name 'modules.alias' -print -exec gzip -cn9 '{}' ';' -quit > \
            "${isofs_dir}/boot/syslinux/hdt/modalias.gz"
    fi

    # Add other aditional/extra files to ${install_dir}/boot/
}
_f_efiboot() {
    # Create a FAT image for the EFI system partition
    _make_efibootimg

    # Copy GRUB and the UEFI shell to the EFI system partition (the El Torito UEFI boot image).
    # These files will actually be used by the firmware to launch the boot loader.
    mcopy -s -i "${efibootimg}" "${efiboot_files[@]}" '::/'

    _msg_info "Done! GRUB set up for UEFI booting successfully."
}
EOF
patch --batch --forward --fuzz=0 "$work/mkarchiso-v92" <"$ROOT/builder/archiso-reproducible-order.patch" >/dev/null ||
  fail "archiso-reproducible-order.patch did not apply cleanly"
bash -O extglob -n "$work/mkarchiso-v92" || fail "patched mkarchiso fixture failed bash -n"

# Execute both patched functions to verify deterministic LC_ALL=C ordering.
mkdir -p "$work/m14/pacstrap/usr/lib/modules/6.1-t2" \
         "$work/m14/pacstrap/usr/lib/modules/6.1-omarchy" \
         "$work/m14/isofs/boot/syslinux" \
         "$work/m14/isofs/EFI/BOOT"
: >"$work/m14/isofs/boot/syslinux/hdt.c32"
printf 'alias omarchy-first\n' >"$work/m14/pacstrap/usr/lib/modules/6.1-omarchy/modules.alias"
printf 'alias t2-second\n' >"$work/m14/pacstrap/usr/lib/modules/6.1-t2/modules.alias"
printf 'x64\n' >"$work/m14/isofs/EFI/BOOT/BOOTx64.EFI"
printf 'ia32\n' >"$work/m14/isofs/EFI/BOOT/BOOTIA32.EFI"
printf 'shell\n' >"$work/m14/isofs/shellx64.efi"
(
  # shellcheck source=/dev/null
  source "$work/mkarchiso-v92"
  # shellcheck disable=SC2034 # consumed by sourced _f_modalias
  pacstrap_dir="$work/m14/pacstrap"
  isofs_dir="$work/m14/isofs"
  # shellcheck disable=SC2034 # consumed by sourced _f_efiboot
  efibootimg="$work/m14/efiboot.img"
  # shellcheck disable=SC2034 # consumed by sourced _f_efiboot
  efiboot_files=("$isofs_dir/EFI" "$isofs_dir/shellx64.efi")
  _make_efibootimg() { :; }
  _msg_info() { :; }
  mmd() { printf 'mmd %s\n' "$3" >>"$work/m14/fat.log"; }
  mcopy() { printf 'mcopy %s\n' "$4" >>"$work/m14/fat.log"; }
  _f_modalias
  _f_efiboot
)
gzip -t "$work/m14/isofs/boot/syslinux/hdt/modalias.gz" || fail "patched modalias.gz is not valid gzip"
[[ $(gzip -dc "$work/m14/isofs/boot/syslinux/hdt/modalias.gz") == "alias omarchy-first" ]] ||
  fail "patched modalias.gz did not pick LC_ALL=C-first modules.alias"
expected_fat=$(printf '%s\n' \
  "mmd ::/EFI" \
  "mmd ::/EFI/BOOT" \
  "mcopy ::/EFI/BOOT/BOOTIA32.EFI" \
  "mcopy ::/EFI/BOOT/BOOTx64.EFI" \
  "mcopy ::/shellx64.efi")
[[ $(cat "$work/m14/fat.log") == "$expected_fat" ]] ||
  fail "patched efiboot copy order was not LC_ALL=C sorted: $(cat "$work/m14/fat.log")"
echo "ok - archiso-reproducible-order.patch sorts modalias.gz and efiboot.img deterministically"

# 15. sanitize_pacman_log normalizes host kernel versions (kernel-modules-hook)
# and the non-Landlock pacman wrapper argv across different build hosts.
mkdir -p "$work/paclog"
cat >"$work/paclog/host-a.log" <<'EOF'
[2026-12-07T01:30:00+0000] [PACMAN] Running '/usr/bin/pacman --disable-sandbox -b /tmp/omarchy-root-image.AAAAAA/rootdir/omarchy-root//var/lib/pacman/ --config=/tmp/pacman.conf.111111 -Sy base'
[2026-12-07T01:30:01+0000] [ALPM-SCRIPTLET] /tmp/alpm_AAA111/.INSTALL: line 2: ok
[2026-12-07T01:30:02+0000] [ALPM-SCRIPTLET] + KVER=7.0.0-42-generic
[2026-12-07T01:30:02+0000] [ALPM-SCRIPTLET] + test -e /usr/lib/modules/backup/7.0.0-42-generic
[2026-12-07T01:30:02+0000] [ALPM-SCRIPTLET] PKVER=1.2.3
EOF
cat >"$work/paclog/host-b.log" <<'EOF'
[2026-12-07T02:45:12+0000] [PACMAN] Running 'pacman -b /tmp/omarchy-root-image.BBBBBB/rootdir/omarchy-root//var/lib/pacman/ --config=/tmp/pacman.conf.222222 -Sy base'
[2026-12-07T02:45:13+0000] [ALPM-SCRIPTLET] /tmp/alpm_BBB222/.INSTALL: line 2: ok
[2026-12-07T02:45:14+0000] [ALPM-SCRIPTLET] + KVER=6.12.5-arch1-1
[2026-12-07T02:45:14+0000] [ALPM-SCRIPTLET] + test -e /usr/lib/modules/backup/6.12.5-arch1-1
[2026-12-07T02:45:14+0000] [ALPM-SCRIPTLET] PKVER=1.2.3
EOF
(
  eval "$(sed -n '/^sanitize_pacman_log()/,/^}/p' "$ROOT/builder/build-root-image.sh")"
  SOURCE_DATE_EPOCH="$EPOCH" sanitize_pacman_log "$work/paclog/host-a.log" /tmp/omarchy-root-image.AAAAAA
  SOURCE_DATE_EPOCH="$EPOCH" sanitize_pacman_log "$work/paclog/host-b.log" /tmp/omarchy-root-image.BBBBBB
)
cmp -s "$work/paclog/host-a.log" "$work/paclog/host-b.log" ||
  fail "sanitize_pacman_log output differed across host kernels/Landlock wrappers"
grep -qF '+ KVER=host-kernel' "$work/paclog/host-a.log" ||
  fail "sanitize_pacman_log did not normalize KVER="
grep -qF '/usr/lib/modules/backup/host-kernel' "$work/paclog/host-a.log" ||
  fail "sanitize_pacman_log did not normalize /usr/lib/modules/backup/<kver>"
grep -qF "Running 'pacman -b " "$work/paclog/host-a.log" ||
  fail "sanitize_pacman_log did not normalize Landlock pacman wrapper argv"
echo "ok - sanitize_pacman_log normalizes host kernel and Landlock pacman wrapper"
grep -qF 'PKVER=1.2.3' "$work/paclog/host-a.log" ||
  fail "sanitize_pacman_log over-matched PKVER="

# 16. Live initramfs microcode override concatenates firmware blobs in sorted order.
mkdir -p "$work/ucode/fw/intel-ucode" "$work/ucode/fw/amd-ucode" "$work/ucode/early/kernel/x86/microcode"
printf 'B-intel' >"$work/ucode/fw/intel-ucode/06-8e-09"
printf 'A-intel' >"$work/ucode/fw/intel-ucode/06-55-07"
printf 'B-amd' >"$work/ucode/fw/amd-ucode/microcode_amd_fam19h.bin"
printf 'A-amd' >"$work/ucode/fw/amd-ucode/microcode_amd.bin"
(
  shopt -s extglob
  # shellcheck source=configs/airootfs/etc/initcpio/install/microcode
  source "$ROOT/configs/airootfs/etc/initcpio/install/microcode"
  # shellcheck disable=SC2034 # read by sourced microcode build()
  _d_fwpath=("$work/ucode/fw")
  EARLYROOT="$work/ucode/early"
  uname() { printf 'x86_64\n'; }
  add_file_early() { cat >"$EARLYROOT/$2"; }
  build
)
[[ $(cat "$work/ucode/early/kernel/x86/microcode/GenuineIntel.bin") == "A-intelB-intel" ]] ||
  fail "microcode hook did not concatenate Intel blobs in LC_ALL=C order"
[[ $(cat "$work/ucode/early/kernel/x86/microcode/AuthenticAMD.bin") == "A-amdB-amd" ]] ||
  fail "microcode hook did not concatenate AMD blobs in LC_ALL=C order"
echo "ok - live initramfs microcode hook concatenates blobs in sorted order"

# 17. builder/build-root-image.sh stamps /usr/lib/clock-epoch to SOURCE_DATE_EPOCH
# before clamp_root_mtimes so the installed system gets the same boot clock floor
# as mkarchiso and dedup-airootfs.sh deduplicates the identical live copy cleanly.
awk '
  /^stamp_clock_epoch "\$stage"$/ { stamped = NR }
  /^clamp_root_mtimes "\$stage" "\$build_start_epoch"$/ { clamped = NR }
  END { exit !(stamped && clamped && stamped < clamped) }
' "$ROOT/builder/build-root-image.sh" ||
  fail "build-root-image.sh must call stamp_clock_epoch before clamp_root_mtimes"
(
  stage="$work/clock-epoch"
  mkdir -p "$stage/usr/lib"
  for fn in stamp_clock_epoch clamp_root_mtimes; do
    fn_body=$(sed -n "/^${fn}() {$/,/^}$/p" "$ROOT/builder/build-root-image.sh")
    [[ -n $fn_body ]] || exit 1
    eval "$fn_body"
  done
  (unset SOURCE_DATE_EPOCH; stamp_clock_epoch "$stage")
  [[ ! -e "$stage/usr/lib/clock-epoch" ]] || exit 2
  build_start=$(( $(date +%s) - 1 ))
  (umask 077; SOURCE_DATE_EPOCH="$EPOCH" stamp_clock_epoch "$stage")
  SOURCE_DATE_EPOCH="$EPOCH" clamp_root_mtimes "$stage" "$build_start"
  [[ -f "$stage/usr/lib/clock-epoch" && ! -s "$stage/usr/lib/clock-epoch" ]] || exit 3
  [[ $(stat -c %a "$stage/usr/lib/clock-epoch") == 644 ]] || exit 4
  [[ $(stat -c %Y "$stage/usr/lib/clock-epoch") == "$EPOCH" ]] || exit 5
  [[ $(stat -c %Y "$stage/usr/lib") == "$EPOCH" ]] || exit 6
) || fail "stamp_clock_epoch did not write a deterministic 0644 /usr/lib/clock-epoch"
echo "ok - build-root-image.sh stamps deterministic /usr/lib/clock-epoch"

# 18. builder/build-root-image.sh rebuild_fontconfig_cache() clamps font
# directory mtimes to SOURCE_DATE_EPOCH before force-rebuilding with fc-cache -rs
# so caches include every font installed after fontconfig's mid-transaction hook
# and stay valid after boot.
grep -qF 'rebuild_fontconfig_cache "$root"' "$ROOT/builder/build-root-image.sh" ||
  fail "build-root-image.sh must call rebuild_fontconfig_cache on \$root"
mkdir -p "$work/fc-root/usr/bin" \
  "$work/fc-root/usr/share/fonts/Adwaita" \
  "$work/fc-root/usr/share/fonts/omarchy"
printf '#!/bin/bash\n' >"$work/fc-root/usr/bin/fc-cache"
chmod +x "$work/fc-root/usr/bin/fc-cache"
touch -m -d '@1800000000' \
  "$work/fc-root/usr/share/fonts/Adwaita" \
  "$work/fc-root/usr/share/fonts/omarchy" \
  "$work/fc-root/usr/share/fonts"
cat >"$work/stubs/arch-chroot" <<'STUB'
#!/bin/bash
printf '%s %s %s %s\n' \
  "$*" \
  "$(stat -c %Y "$1/usr/share/fonts")" \
  "$(stat -c %Y "$1/usr/share/fonts/Adwaita")" \
  "$(stat -c %Y "$1/usr/share/fonts/omarchy")" >>"$TEST_FC_LOG"
STUB
chmod +x "$work/stubs/arch-chroot"
export TEST_FC_LOG="$work/fc-cache.log"
: >"$TEST_FC_LOG"
(
  fn_body=$(sed -n '/^rebuild_fontconfig_cache() {$/,/^}$/p' "$ROOT/builder/build-root-image.sh")
  [[ -n $fn_body ]] || exit 1
  eval "$fn_body"
  (unset SOURCE_DATE_EPOCH; PATH="$work/stubs:$PATH" rebuild_fontconfig_cache "$work/fc-root")
  SOURCE_DATE_EPOCH="$EPOCH" PATH="$work/stubs:$PATH" rebuild_fontconfig_cache "$work/fc-root"
  mkdir -p "$work/fc-empty/usr/share/fonts"
  SOURCE_DATE_EPOCH="$EPOCH" PATH="$work/stubs:$PATH" rebuild_fontconfig_cache "$work/fc-empty"
) || fail "rebuild_fontconfig_cache failed or is missing"
[[ $(wc -l <"$TEST_FC_LOG") == 2 ]] ||
  fail "rebuild_fontconfig_cache invoked arch-chroot unexpected number of times"
grep -qxF "$work/fc-root fc-cache -rs 1800000000 1800000000 1800000000" "$TEST_FC_LOG" ||
  fail "rebuild_fontconfig_cache altered font dir mtimes when SOURCE_DATE_EPOCH was unset"
grep -qxF "$work/fc-root fc-cache -rs $EPOCH $EPOCH $EPOCH" "$TEST_FC_LOG" ||
  fail "rebuild_fontconfig_cache did not clamp font dir mtimes before running fc-cache -rs"
echo "ok - rebuild_fontconfig_cache clamps font dir mtimes and force-rebuilds fontconfig cache"
