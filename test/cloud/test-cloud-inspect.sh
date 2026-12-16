#!/bin/bash
#
# Read-only disk image hygiene and contract verification for a built Omarchy
# Tiny Cloud .raw image (requires root / sudo -n for loop mount).

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: test-cloud-inspect.sh <image.raw>

Verify partition layout, UEFI bootloader, initramfs cloud modules, and machine
identity hygiene of a built Omarchy Tiny Cloud raw disk image (read-only).
EOF
}

if [[ ${1:-} == "-h" || ${1:-} == "--help" ]]; then
  usage
  exit 0
fi

IMAGE="${1:-}"
[[ -n $IMAGE ]] || { usage >&2; exit 1; }
[[ -f $IMAGE ]] || { echo "FAIL: image not found: $IMAGE" >&2; exit 1; }
IMAGE=$(realpath "$IMAGE")

if (( EUID != 0 )); then
  if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    exec sudo -n "$0" "$IMAGE"
  else
    echo "FAIL: test-cloud-inspect.sh requires root (or passwordless sudo) for read-only loop mount" >&2
    exit 1
  fi
fi

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$(( PASS_COUNT + 1 ))
  printf 'ok - %s\n' "$*"
}

fail() {
  FAIL_COUNT=$(( FAIL_COUNT + 1 ))
  printf 'FAIL - %s\n' "$*" >&2
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/omarchy-cloud-inspect.XXXXXX")
ESP_LOOP=""
ROOT_LOOP=""
cleanup() {
  umount -R "$WORK/mnt" 2>/dev/null || true
  [[ -n $ESP_LOOP ]] && losetup -d "$ESP_LOOP" 2>/dev/null || true
  [[ -n $ROOT_LOOP ]] && losetup -d "$ROOT_LOOP" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "=== Inspecting $IMAGE ==="

# 1. Size alignment (1 MiB for Azure VHD) & GPT verification
raw_bytes=$(stat -c '%s' "$IMAGE")
if (( raw_bytes > 0 && raw_bytes % (1024 * 1024) == 0 )); then
  pass "raw image size is 1 MiB-aligned ($raw_bytes bytes)"
else
  fail "raw image size is not 1 MiB-aligned ($raw_bytes bytes)"
fi

if sfdisk --verify "$IMAGE" >/dev/null 2>&1; then
  pass "GPT partition table passes sfdisk --verify"
else
  fail "GPT partition table failed sfdisk --verify"
fi

if [[ -f "$IMAGE.sha256" ]]; then
  if (cd "$(dirname -- "$IMAGE")" && sha256sum -c "$(basename -- "$IMAGE").sha256" >/dev/null 2>&1); then
    pass ".sha256 sidecar matches image"
  else
    fail ".sha256 sidecar mismatch"
  fi
fi

part_json=$(sfdisk --json "$IMAGE")
sec=$(jq -r '.partitiontable.sectorsize // 512' <<<"$part_json")
esp_off=$(( $(jq -r '.partitiontable.partitions[0].start' <<<"$part_json") * sec ))
esp_len=$(( $(jq -r '.partitiontable.partitions[0].size' <<<"$part_json") * sec ))
root_off=$(( $(jq -r '.partitiontable.partitions[1].start' <<<"$part_json") * sec ))
root_len=$(( $(jq -r '.partitiontable.partitions[1].size' <<<"$part_json") * sec ))

ESP_LOOP=$(losetup --find --show -r --offset "$esp_off" --sizelimit "$esp_len" "$IMAGE")
ROOT_LOOP=$(losetup --find --show -r --offset "$root_off" --sizelimit "$root_len" "$IMAGE")
mkdir -p "$WORK/mnt"

root_fstype=$(blkid -s TYPE -o value "$ROOT_LOOP" 2>/dev/null || echo "ext4")
if [[ $root_fstype == "ext4" ]]; then
  mount -o ro,noload "$ROOT_LOOP" "$WORK/mnt"
else
  mount -o ro "$ROOT_LOOP" "$WORK/mnt"
fi
mount -o ro "$ESP_LOOP" "$WORK/mnt/boot"

# 2. UEFI boot artifacts
if [[ -s "$WORK/mnt/boot/EFI/BOOT/BOOTX64.EFI" || -s "$WORK/mnt/boot/EFI/BOOT/BOOTAA64.EFI" ]]; then
  pass "UEFI removable fallback binary present (BOOTX64.EFI / BOOTAA64.EFI)"
else
  fail "missing UEFI removable fallback binary under /boot/EFI/BOOT/"
fi

if [[ -s "$WORK/mnt/boot/loader/entries/omarchy-cloud.conf" ]]; then
  pass "systemd-boot loader entry omarchy-cloud.conf present"
else
  fail "missing /boot/loader/entries/omarchy-cloud.conf"
fi

if [[ ! -e "$WORK/mnt/boot/loader/random-seed" ]]; then
  pass "no baked /boot/loader/random-seed on ESP"
else
  fail "baked /boot/loader/random-seed found on ESP"
fi

# 3. Machine identity hygiene
if [[ -f "$WORK/mnt/etc/machine-id" && ! -s "$WORK/mnt/etc/machine-id" ]]; then
  pass "/etc/machine-id is empty (0 bytes)"
else
  fail "/etc/machine-id missing or non-empty"
fi

if ! compgen -G "$WORK/mnt/etc/ssh/ssh_host_*_key*" >/dev/null; then
  pass "zero pre-baked SSH host keys"
else
  fail "pre-baked SSH host keys found under /etc/ssh/"
fi

if [[ ! -e "$WORK/mnt/etc/pacman.d/gnupg" ]]; then
  pass "no baked /etc/pacman.d/gnupg keyring"
else
  fail "baked /etc/pacman.d/gnupg found"
fi

if [[ -f "$WORK/mnt/var/lib/omarchy/image/target" ]] &&
   grep -qx 'profile=cloud' "$WORK/mnt/var/lib/omarchy/image/target" &&
   [[ -e "$WORK/mnt/var/lib/omarchy/image/pacman-keyring" ]]; then
  pass "image target manifest (profile=cloud) and deferred pacman-keyring marker present"
else
  fail "missing or invalid /var/lib/omarchy/image/{target,pacman-keyring}"
fi

if awk -F: '$3 >= 1000 && $3 < 65534 { exit 1 }' "$WORK/mnt/etc/passwd"; then
  pass "zero pre-baked human users (UID 1000..65533)"
else
  fail "pre-baked human user found in /etc/passwd"
fi

# 4. Cold-boot optimization (ldconfig + /etc/.updated + /var/.updated >= /usr mtime)
usr_mtime=$(stat -c '%Y' "$WORK/mnt/usr")
etc_upd=$(stat -c '%Y' "$WORK/mnt/etc/.updated" 2>/dev/null || echo 0)
var_upd=$(stat -c '%Y' "$WORK/mnt/var/.updated" 2>/dev/null || echo 0)
if [[ -s "$WORK/mnt/etc/ld.so.cache" ]] && (( etc_upd >= usr_mtime && var_upd >= usr_mtime )); then
  pass "ld.so.cache populated and /etc/.updated + /var/.updated >= /usr mtime"
else
  fail "ld.so.cache or .updated timestamps invalid (usr=$usr_mtime etc=$etc_upd var=$var_upd)"
fi

# 5. Initramfs + builtin cloud driver verification
initrd=""
for candidate in "$WORK/mnt"/boot/initramfs-*.img; do
  [[ -s $candidate ]] && { initrd="$candidate"; break; }
done
if [[ -n $initrd ]]; then
  kver=$(basename "$(find "$WORK/mnt/usr/lib/modules" -mindepth 1 -maxdepth 1 -type d | head -n1)")
  builtin_file="$WORK/mnt/usr/lib/modules/$kver/modules.builtin"
  initrd_files=$(lsinitcpio "$initrd")
  for mod in nvme ena virtio_blk virtio_scsi virtio_net vkms "$root_fstype"; do
    alt="${mod//_/-}"
    if grep -Eq "/(${mod}|${alt})\.ko" "$builtin_file" 2>/dev/null ||
       grep -Eq "(^|/)(${mod}|${alt})\.ko" <<<"$initrd_files"; then
      pass "cloud driver available (builtin or initramfs): $mod"
    else
      fail "required cloud driver missing from kernel builtin & initramfs: $mod"
    fi
  done
else
  fail "no initramfs image found under /boot/"
fi

# 6. Key cloud binaries & enabled services
for bin in gliff-server gliff-probe Hyprland omarchy-tiny-background cloud-init growpart tailscaled seatd; do
  if [[ -x "$WORK/mnt/usr/bin/$bin" || -x "$WORK/mnt/usr/share/omarchy/bin/$bin" ]]; then
    pass "binary present: $bin"
  else
    fail "binary missing: $bin"
  fi
done

for grp in wheel seat video render input; do
  if grep -q "^${grp}:" "$WORK/mnt/etc/group"; then
    pass "group present: $grp"
  else
    fail "group missing: $grp"
  fi
done

if [[ -L "$WORK/mnt/etc/systemd/user/default.target.wants/omarchy-tiny-headless.service" ]] &&
   [[ -L "$WORK/mnt/etc/systemd/system/multi-user.target.wants/seatd.service" ]] &&
   [[ -L "$WORK/mnt/etc/systemd/system/multi-user.target.wants/sshd.service" ]]; then
  pass "core headless/cloud systemd units enabled (omarchy-tiny-headless, seatd, sshd)"
else
  fail "missing enabled symlink for omarchy-tiny-headless, seatd, or sshd"
fi

if [[ ! -e "$WORK/mnt/usr/lib/snapper/plugins/20-omarchy-boot" ]]; then
  pass "omarchy-boot-systemd snapper UKI marker excluded (stock mkinitcpio active)"
else
  fail "usr/lib/snapper/plugins/20-omarchy-boot present (would trigger UKI backend on pacman -Syu)"
fi

echo "=== Inspect Summary: $PASS_COUNT passed, $FAIL_COUNT failed ==="
(( FAIL_COUNT == 0 ))
