#!/bin/bash
# Read-only disk image hygiene and contract verification for a built Omarchy
# Cloud .raw image (requires root / passwordless sudo for loop mount).

set -euo pipefail

IMAGE="${1:-}"
[[ $IMAGE == "-h" || $IMAGE == "--help" ]] && { echo "Usage: test-cloud-inspect.sh <image.raw>"; exit 0; }
[[ -n $IMAGE && -f $IMAGE ]] || { echo "FAIL: image not found: ${IMAGE:-<missing>}" >&2; exit 1; }
IMAGE=$(realpath "$IMAGE")
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd)

if (( EUID != 0 )); then
  command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null && exec sudo -n "$0" "$IMAGE"
  echo "FAIL: test-cloud-inspect.sh requires root or passwordless sudo" >&2; exit 1
fi

PASS_COUNT=0 FAIL_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); printf 'ok - %s\n' "$*"; }
fail() { FAIL_COUNT=$((FAIL_COUNT + 1)); printf 'FAIL - %s\n' "$*" >&2; }
check() { local desc="$1"; shift; if "$@"; then pass "$desc"; else fail "$desc"; fi; }

pe_coff_machine() {
  local f=$1 magic pe_off
  magic=$(dd if="$f" bs=1 count=2 status=none | od -An -tx1 | tr -d ' \n'); [[ $magic == 4d5a ]] || return 1
  pe_off=$(dd if="$f" bs=1 skip=60 count=4 status=none | od -An -tu4 | tr -d ' \n'); [[ $pe_off =~ ^[0-9]+$ ]] || return 1
  [[ $(dd if="$f" bs=1 skip="$pe_off" count=4 status=none | od -An -tx1 | tr -d ' \n') == 50450000 ]] || return 1
  dd if="$f" bs=1 skip="$((pe_off + 4))" count=2 status=none | od -An -tx2 | tr -d ' \n'
}

EXPECTED_ARCH=""
[[ -f "$IMAGE.buildinfo" ]] && EXPECTED_ARCH=$(awk -F= '$1 == "arch" { print $2; exit }' "$IMAGE.buildinfo")
if [[ -z $EXPECTED_ARCH ]]; then
  case "${IMAGE##*/}" in *aarch64*|*arm64*) EXPECTED_ARCH="aarch64" ;; *x86_64*) EXPECTED_ARCH="x86_64" ;; esac
fi
case "$EXPECTED_ARCH" in
x86_64)  EFI_NAME="BOOTX64.EFI";  PE_MACH="8664"; ROOT_TYPE="4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709" ;;
aarch64) EFI_NAME="BOOTAA64.EFI"; PE_MACH="aa64"; ROOT_TYPE="B921B045-1DF0-41C3-AF44-4C6F280D3FAE" ;;
*) echo "FAIL: could not infer arch from $IMAGE" >&2; exit 1 ;;
esac

WORK=$(mktemp -d "${TMPDIR:-/tmp}/omarchy-cloud-inspect.XXXXXX")
ESP_LOOP="" ROOT_LOOP=""
cleanup() {
  local busy=0
  mountpoint -q "$WORK/mnt/boot" 2>/dev/null && { umount "$WORK/mnt/boot" || busy=1; }
  mountpoint -q "$WORK/mnt" 2>/dev/null && { umount -R "$WORK/mnt" || busy=1; }
  if (( busy == 0 )); then
    [[ -n $ESP_LOOP ]] && losetup -d "$ESP_LOOP" 2>/dev/null || true
    [[ -n $ROOT_LOOP ]] && losetup -d "$ROOT_LOOP" 2>/dev/null || true
    rm -rf --one-file-system "$WORK"
  fi
}
trap cleanup EXIT

# 1. GPT & partition alignment
check "sfdisk --verify passes" sfdisk --verify "$IMAGE"
part_json=$(sfdisk --json "$IMAGE")
sector_size=$(jq -r '.partitiontable.sectorsize // 512' <<<"$part_json")
esp_start=$(jq -r '.partitiontable.partitions[0].start' <<<"$part_json")
esp_size=$(jq -r '.partitiontable.partitions[0].size' <<<"$part_json")
root_start=$(jq -r '.partitiontable.partitions[1].start' <<<"$part_json")
root_size=$(jq -r '.partitiontable.partitions[1].size' <<<"$part_json")
root_partuuid=$(jq -r '.partitiontable.partitions[1].uuid' <<<"$part_json")
check "GPT has 2 partitions (ESP + root)" test "$(jq '.partitiontable.partitions | length' <<<"$part_json")" -eq 2
check "ESP type matches C12A7328" grep -iq '^C12A7328-F81F-11D2-BA4B-00A0C93EC93B$' <<<"$(jq -r '.partitiontable.partitions[0].type' <<<"$part_json")"
check "root GPT type matches $EXPECTED_ARCH" grep -iq "^${ROOT_TYPE}$" <<<"$(jq -r '.partitiontable.partitions[1].type' <<<"$part_json")"

ESP_LOOP=$(losetup --find --show --read-only --offset $((esp_start * sector_size)) --sizelimit $((esp_size * sector_size)) "$IMAGE")
ROOT_LOOP=$(losetup --find --show --read-only --offset $((root_start * sector_size)) --sizelimit $((root_size * sector_size)) "$IMAGE")
mkdir -p "$WORK/mnt"
mount -o ro "$ROOT_LOOP" "$WORK/mnt"
mount -o ro "$ESP_LOOP" "$WORK/mnt/boot"

# 2. UEFI bootloader, kernel & initramfs driver matrix
check "UEFI fallback $EFI_NAME present with PE 0x$PE_MACH" test "$(pe_coff_machine "$WORK/mnt/boot/EFI/BOOT/$EFI_NAME" || true)" = "$PE_MACH"
check "loader entry references root PARTUUID=$root_partuuid" grep -iq "root=PARTUUID=${root_partuuid}" "$WORK/mnt/boot/loader/entries/omarchy-cloud.conf"
check "no baked ESP random-seed" test ! -e "$WORK/mnt/boot/loader/random-seed"

kernel_img=$(find "$WORK/mnt/boot" -maxdepth 1 -name 'vmlinuz-*' | head -n1 || true)
initrd_img=$(find "$WORK/mnt/boot" -maxdepth 1 -name 'initramfs-*.img' | head -n1 || true)
check "kernel EFI-stub matches PE 0x$PE_MACH" test -n "$kernel_img" -a "$(pe_coff_machine "$kernel_img" || true)" = "$PE_MACH"
if [[ $EXPECTED_ARCH == aarch64 ]]; then
  # shellcheck source=../../builder/arm64-kernel-image.sh
  source "$REPO_ROOT/builder/arm64-kernel-image.sh"
  check "aarch64 kernel has ARMd magic" is_raw_arm64_kernel_image "$kernel_img"
fi
check "non-empty initramfs present" test -s "$initrd_img"
check "lsinitcpio available for initramfs driver check" command -v lsinitcpio
if [[ -s $initrd_img ]] && command -v lsinitcpio >/dev/null 2>&1; then
  initrd_list=$(lsinitcpio "$initrd_img")
  kver=$(basename "$(find "$WORK/mnt/usr/lib/modules" -mindepth 1 -maxdepth 1 -type d | head -n1)")
  for mod in nvme ena gve virtio_blk virtio_scsi virtio_net hv_vmbus hv_storvsc hv_netvsc vkms; do
    if grep -Eq "(^|/)(${mod}|${mod//_/-})\.ko" <<<"$initrd_list" || grep -Eq "(^|/)(${mod}|${mod//_/-})\.ko" "$WORK/mnt/usr/lib/modules/$kver/modules.builtin" 2>/dev/null; then
      pass "driver available in initramfs/kernel: $mod"
    else
      fail "missing cloud driver: $mod"
    fi
  done
  for mod in virtiofs vmw_vsock_virtio_transport; do
    if grep -Eq "(^|/)(${mod}|${mod//_/-})\.ko" "$WORK/mnt/usr/lib/modules/$kver/modules.builtin" 2>/dev/null ||
       [[ -n $(find "$WORK/mnt/usr/lib/modules/$kver/kernel" \( -name "${mod}.ko*" -o -name "${mod//_/-}.ko*" \) -print -quit 2>/dev/null) ]]; then
      pass "local-VM kernel driver available: $mod"
    else
      fail "missing local-VM kernel driver: $mod"
    fi
  done
fi

# 3. Hygiene, accounts, keyring deferral, Cloud & services
check "/etc/machine-id is 0 bytes" test -f "$WORK/mnt/etc/machine-id" -a ! -s "$WORK/mnt/etc/machine-id"
check "no baked SSH host keys" test -z "$(find "$WORK/mnt/etc/ssh" -maxdepth 1 -name 'ssh_host_*' -print -quit 2>/dev/null)"
check "no baked pacman gnupg keyring" test ! -d "$WORK/mnt/etc/pacman.d/gnupg"
check "deferred pacman-keyring & profile=cloud markers present" grep -qx 'profile=cloud' "$WORK/mnt/var/lib/omarchy/image/target"
check "pacman-keyring marker present" test -f "$WORK/mnt/var/lib/omarchy/image/pacman-keyring"
# shellcheck disable=SC2016 # $1/$2/$3 are awk field variables, not shell expansions
check "root account locked and no empty /etc/shadow passwords" awk -F: '$1 == "root" && $2 !~ /^[!*]/ { exit 1 } $2 == "" { exit 1 }' "$WORK/mnt/etc/shadow"
# shellcheck disable=SC2016
check "no pre-baked human users (UID 1000..65533)" awk -F: '$3 >= 1000 && $3 < 65534 { exit 1 }' "$WORK/mnt/etc/passwd"
check "sshdgenkeys.service masked" test "$(readlink "$WORK/mnt/etc/systemd/system/sshdgenkeys.service" 2>/dev/null || true)" = "/dev/null"
check "seatd.service drop-in grants ReadWritePaths=/run" grep -qx 'ReadWritePaths=/run' "$WORK/mnt/etc/systemd/system/seatd.service.d/10-omarchy-cloud.conf"
check "zz-omarchy-cloud.conf present and uses plain module names without '?' suffixes" bash -c '[[ -f "$1/etc/mkinitcpio.conf.d/zz-omarchy-cloud.conf" ]] && ! grep -Eq "^[^#]*\?" "$1/etc/mkinitcpio.conf.d/zz-omarchy-cloud.conf"' _ "$WORK/mnt"
check "omarchy-cloud-headless drop-in gates startup on /run headless-uid-%U marker" grep -qx 'ConditionPathExists=/run/omarchy-cloud/headless-uid-%U' "$WORK/mnt/etc/systemd/user/omarchy-cloud-headless.service.d/10-omarchy-cloud.conf"
check "fallback DHCP networkd unit present" test -f "$WORK/mnt/etc/systemd/network/20-omarchy-cloud-dhcp.network"
check "/etc/skel foot.ini, keyring, and Virtual-1 monitors.lua seeded" \
  bash -c '[[ -s "$1/etc/skel/.local/state/omarchy/current/theme/foot.ini" && -s "$1/etc/skel/.local/share/keyrings/Default_keyring.keyring" ]] && grep -q "Virtual-1" "$1/etc/skel/.config/hypr/monitors.lua"' _ "$WORK/mnt"
check "omarchy-cloud-headless.service enabled for default.target" test -L "$WORK/mnt/etc/systemd/user/default.target.wants/omarchy-cloud-headless.service"

for unit in seatd.service systemd-networkd.service sshd.service tailscaled.service \
  omarchy-cloud-setup.service omarchy-provision-hardware.service \
  cloud-init-local.service cloud-config.service cloud-final.service; do
  check "systemd unit enabled: $unit" test -n "$(find "$WORK/mnt/etc/systemd/system" -name "$unit" -type l -print -quit 2>/dev/null)"
done

echo "=== Summary: $PASS_COUNT passed, $FAIL_COUNT failed ==="
(( FAIL_COUNT == 0 ))
