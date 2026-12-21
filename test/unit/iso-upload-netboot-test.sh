#!/bin/bash
#
# omarchy-iso-upload-netboot stages the HTTP netboot tree from a verified x86_64
# release ISO, checks its embedded SHA-256 and SHA-512 sums, generates boot.ipxe,
# and uploads it immutably to Omarchy:omarchy/netboot/<version>/.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
UPLOAD="$ROOT/bin/omarchy-iso-upload-netboot"

fails=0
check() { # desc, expected, actual
  if [[ $3 != "$2" ]]; then
    echo "FAIL: $1 (want '$2', got '$3')"
    fails=1
    return
  fi
  echo "ok: $1"
}

[[ -x $UPLOAD ]] || { echo "FAIL: $UPLOAD missing or not executable"; exit 1; }

BOX=$(mktemp -d)
trap 'rm -rf "$BOX"' EXIT
export HOME=$BOX/home
unset RCLONE_CONFIG
mkdir -p "$HOME/.config/rclone" "$BOX/work" "$BOX/release"
printf '[Omarchy]\ntype = local\n' >"$HOME/.config/rclone/rclone.conf"
cd "$BOX/work"

make_fake_iso() { # dest, root_bytes, [corrupt_sha]
  local dest=$1 root_bytes=$2 corrupt=${3:-}
  local src=$BOX/src
  rm -rf "$src"
  mkdir -p "$src/arch/boot/x86_64" "$src/arch/x86_64"
  printf 'kernel-omarchy' >"$src/arch/boot/x86_64/vmlinuz-linux-omarchy"
  printf 'initrd-omarchy' >"$src/arch/boot/x86_64/initramfs-linux-omarchy.img"
  printf 'kernel-t2' >"$src/arch/boot/x86_64/vmlinuz-linux-t2"
  printf 'initrd-t2' >"$src/arch/boot/x86_64/initramfs-linux-t2.img"
  printf 'airootfs-data' >"$src/arch/x86_64/airootfs.sfs"
  printf '%s' "$root_bytes" >"$src/arch/x86_64/omarchy-root.sfs"
  printf 'layer-data' >"$src/arch/x86_64/omarchy-layer.intel-ptl-ipu7.tar.zst"
  (
    cd "$src/arch/x86_64"
    sha512sum airootfs.sfs >airootfs.sha512
    sha256sum omarchy-root.sfs omarchy-layer.intel-ptl-ipu7.tar.zst >omarchy-root.sfs.sha256
    if [[ $corrupt == corrupt ]]; then
      printf 'corrupted' >omarchy-root.sfs
    elif [[ $corrupt == traversal ]]; then
      printf '%s  ../escape.sfs\n' "$(sha256sum omarchy-root.sfs | awk '{print $1}')" >omarchy-root.sfs.sha256
    fi
  )
  bsdtar --format iso9660 -cf "$dest" -C "$src" arch
}

run_up() { "$UPLOAD" "$@" >"$BOX/out" 2>&1 && echo 0 || echo $?; }

# 1. Valid release ISO publishes the full netboot tree + boot.ipxe
iso="$BOX/release/omarchy-9.9.9-x86.iso"
make_fake_iso "$iso" "root-v1"
check "new x86 release uploads netboot tree" 0 "$(run_up "$iso")"
check "vmlinuz published" "kernel-omarchy" "$(cat omarchy/netboot/9.9.9/arch/boot/x86_64/vmlinuz-linux-omarchy)"
check "t2 kernel published" "kernel-t2" "$(cat omarchy/netboot/9.9.9/arch/boot/x86_64/vmlinuz-linux-t2)"
check "airootfs.sfs published" "airootfs-data" "$(cat omarchy/netboot/9.9.9/arch/x86_64/airootfs.sfs)"
check "omarchy-root.sfs published" "root-v1" "$(cat omarchy/netboot/9.9.9/arch/x86_64/omarchy-root.sfs)"
check "hardware layer published" "layer-data" "$(cat omarchy/netboot/9.9.9/arch/x86_64/omarchy-layer.intel-ptl-ipu7.tar.zst)"
check "boot.ipxe references versioned URL" 1 "$(grep -c 'https://iso.omarchy.org/netboot/9.9.9' omarchy/netboot/9.9.9/boot.ipxe)"
check "boot.ipxe handles Apple T2 without space in iseq" 1 "$(grep -c 'set apple Apple Inc.' omarchy/netboot/9.9.9/boot.ipxe)"

# 2. Re-run of identical ISO is idempotent
check "re-run with same ISO succeeds" 0 "$(run_up "$iso")"

# 3. Re-spin with different bytes under same version is refused
make_fake_iso "$iso" "root-v2"
check "re-spin with changed bytes is refused" 1 "$(run_up "$iso")"
check "published omarchy-root.sfs keeps original bytes" "root-v1" "$(cat omarchy/netboot/9.9.9/arch/x86_64/omarchy-root.sfs)"

# 4. Corrupt root image fails verification before uploading
iso_bad="$BOX/release/omarchy-9.9.10-x86.iso"
make_fake_iso "$iso_bad" "root-v1" corrupt
check "corrupt root image is refused before upload" 1 "$(run_up "$iso_bad")"
check "corrupt root image reports checksum mismatch" 1 "$(grep -c 'omarchy-root.sfs: FAILED' "$BOX/out")"
check "corrupt release publishes nothing" 0 "$([[ -d omarchy/netboot/9.9.10 ]] && echo 1 || echo 0)"

# 5. Path traversal in omarchy-root.sfs.sha256 is refused
iso_trav="$BOX/release/omarchy-9.9.11-x86.iso"
make_fake_iso "$iso_trav" "root-v1" traversal
check "unsafe path in sha256 manifest is refused" 1 "$(run_up "$iso_trav")"
check "unsafe path reports exact refusal reason" 1 "$(grep -c 'Refused: unsafe filename' "$BOX/out")"
check "unsafe path publishes nothing" 0 "$([[ -d omarchy/netboot/9.9.11 ]] && echo 1 || echo 0)"

# 6. OEM, devssh, non-x86, and invalid version names are refused with exact reasons
for pair in   "omarchy-oem-9.9.9-x86.iso|Refused: OEM and dev-SSH"   "omarchy-9.9.9-devssh-x86.iso|Refused: OEM and dev-SSH"   "omarchy-9.9.9-aarch64.iso|Refused: expected omarchy-<version>-x86.iso"; do
  bad_name=${pair%%|*}
  want_msg=${pair#*|}
  cp "$iso" "$BOX/release/$bad_name"
  check "$bad_name is refused" 1 "$(run_up "$BOX/release/$bad_name")"
  check "$bad_name reports refusal reason" 1 "$(grep -Fc "$want_msg" "$BOX/out")"
done
check "path traversal version argument is refused" 1 "$(run_up "$iso" "../escape")"
check "path traversal version reports invalid version" 1 "$(grep -c 'Error: invalid version:' "$BOX/out")"


# 7. Upload order: arch/ uploads before boot.ipxe, and read-only ISO dir stages in /tmp not $PWD
mkdir -p "$BOX/shim" "$BOX/ro-iso" "$BOX/ro-cwd"
REAL_RCLONE=$(command -v rclone)
cat >"$BOX/shim/rclone" <<SHIM
#!/bin/bash
printf '%s\n' "\$*" >>"$BOX/rclone.calls"
exec "$REAL_RCLONE" "\$@"
SHIM
chmod +x "$BOX/shim/rclone"

make_fake_iso "$BOX/ro-iso/omarchy-9.9.12-x86.iso" "root-order"
mkdir -p "$BOX/ro-cwd/omarchy"
chmod 555 "$BOX/ro-iso" "$BOX/ro-cwd"
: >"$BOX/rclone.calls"
rc=0
(cd "$BOX/ro-cwd" && env -u TMPDIR PATH="$BOX/shim:$PATH" "$UPLOAD" "$BOX/ro-iso/omarchy-9.9.12-x86.iso" >"$BOX/out" 2>&1) || rc=$?
chmod 755 "$BOX/ro-iso" "$BOX/ro-cwd"
check "read-only ISO dir and read-only PWD upload cleanly via /tmp" 0 "$rc"
check "arch/ uploads first" 1 "$(sed -n '1p' "$BOX/rclone.calls" | grep -c 'netboot/9.9.12/arch/')"
check "boot.ipxe uploads second" 1 "$(sed -n '2p' "$BOX/rclone.calls" | grep -c 'netboot/9.9.12/')"
check "boot.ipxe is scoped via --files-from" 1 "$(sed -n '2p' "$BOX/rclone.calls" | grep -c -- '--files-from')"

((fails == 0))
