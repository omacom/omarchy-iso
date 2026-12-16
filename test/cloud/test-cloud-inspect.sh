#!/bin/bash
#
# Read-only disk image hygiene and contract verification for a built Omarchy
# Tiny Cloud .raw image (requires root / sudo -n for loop mount).

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: test-cloud-inspect.sh <image.raw>

Verify partition layout, UEFI bootloader and kernel architecture, boot
identifiers, initramfs required-driver matrix, service enablement, and machine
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
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd)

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

read_buildinfo_key() {
  local file="$1" key="$2"
  awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$file"
}

pe_coff_machine() {
  local file=$1
  local magic pe_off pe_sig mach
  magic=$(dd if="$file" bs=1 count=2 status=none | od -An -tx1 | tr -d ' \n')
  [[ $magic == 4d5a ]] || return 1
  pe_off=$(dd if="$file" bs=1 skip=60 count=4 status=none | od -An -tu4 | tr -d ' \n')
  [[ $pe_off =~ ^[0-9]+$ ]] || return 1
  pe_sig=$(dd if="$file" bs=1 skip="$pe_off" count=4 status=none | od -An -tx1 | tr -d ' \n')
  [[ $pe_sig == 50450000 ]] || return 1
  mach=$(dd if="$file" bs=1 skip="$((pe_off + 4))" count=2 status=none | od -An -tx2 | tr -d ' \n')
  printf '%s\n' "$mach"
}

# Determine expected architecture from .buildinfo or image filename.
EXPECTED_ARCH=""
if [[ -f "$IMAGE.buildinfo" ]]; then
  EXPECTED_ARCH=$(read_buildinfo_key "$IMAGE.buildinfo" arch)
fi
if [[ -z $EXPECTED_ARCH ]]; then
  case "$(basename -- "$IMAGE")" in
  *aarch64*|*arm64*) EXPECTED_ARCH="aarch64" ;;
  *x86_64*|*amd64*)  EXPECTED_ARCH="x86_64" ;;
  esac
fi

case "$EXPECTED_ARCH" in
x86_64)
  EXPECTED_EFI="BOOTX64.EFI"
  EXPECTED_PE_MACHINE="8664"
  EXPECTED_ROOT_GPT_TYPE="4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709"
  ;;
aarch64|arm64)
  EXPECTED_ARCH="aarch64"
  EXPECTED_EFI="BOOTAA64.EFI"
  EXPECTED_PE_MACHINE="aa64"
  EXPECTED_ROOT_GPT_TYPE="B921B045-1DF0-41C3-AF44-4C6F280D3FAE"
  ;;
*)
  echo "FAIL: could not determine expected architecture from .buildinfo or filename: $IMAGE" >&2
  exit 1
  ;;
esac

WORK=$(mktemp -d "${TMPDIR:-/tmp}/omarchy-cloud-inspect.XXXXXX")
ESP_LOOP=""
ROOT_LOOP=""
cleanup() {
  local unmount_failed=0
  if mountpoint -q "$WORK/mnt/boot" 2>/dev/null; then
    umount "$WORK/mnt/boot" || unmount_failed=1
  fi
  if mountpoint -q "$WORK/mnt" 2>/dev/null; then
    umount -R "$WORK/mnt" || unmount_failed=1
  fi
  if (( unmount_failed == 0 )); then
    [[ -n $ESP_LOOP ]] && losetup -d "$ESP_LOOP" 2>/dev/null || true
    [[ -n $ROOT_LOOP ]] && losetup -d "$ROOT_LOOP" 2>/dev/null || true
    rm -rf --one-file-system "$WORK"
  else
    echo "WARNING: mount still active under $WORK/mnt; leaving workdir in place" >&2
  fi
}
trap cleanup EXIT

echo "=== Inspecting $IMAGE (expected arch: $EXPECTED_ARCH) ==="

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
esp_type=$(jq -r '.partitiontable.partitions[0].type' <<<"$part_json" | tr '[:lower:]' '[:upper:]')
root_off=$(( $(jq -r '.partitiontable.partitions[1].start' <<<"$part_json") * sec ))
root_len=$(( $(jq -r '.partitiontable.partitions[1].size' <<<"$part_json") * sec ))
root_type=$(jq -r '.partitiontable.partitions[1].type' <<<"$part_json" | tr '[:lower:]' '[:upper:]')
root_partuuid=$(jq -r '.partitiontable.partitions[1].uuid' <<<"$part_json" | tr '[:upper:]' '[:lower:]')

if [[ $esp_type == "C12A7328-F81F-11D2-BA4B-00A0C93EC93B" ]]; then
  pass "partition 1 GPT type is EFI System Partition"
else
  fail "partition 1 GPT type mismatch: $esp_type"
fi

if [[ $root_type == "$EXPECTED_ROOT_GPT_TYPE" ]]; then
  pass "partition 2 GPT type matches $EXPECTED_ARCH root GUID ($root_type)"
else
  fail "partition 2 GPT type mismatch for $EXPECTED_ARCH (got $root_type, expected $EXPECTED_ROOT_GPT_TYPE)"
fi

ESP_LOOP=$(losetup --find --show -r --offset "$esp_off" --sizelimit "$esp_len" "$IMAGE")
ROOT_LOOP=$(losetup --find --show -r --offset "$root_off" --sizelimit "$root_len" "$IMAGE")
mkdir -p "$WORK/mnt"

esp_fs_uuid=$(blkid -s UUID -o value "$ESP_LOOP" 2>/dev/null || true)
root_fs_uuid=$(blkid -s UUID -o value "$ROOT_LOOP" 2>/dev/null || true)
root_fstype=$(blkid -s TYPE -o value "$ROOT_LOOP" 2>/dev/null || echo "ext4")

if [[ $root_fstype == "ext4" ]]; then
  mount -o ro,noload "$ROOT_LOOP" "$WORK/mnt"
else
  mount -o ro "$ROOT_LOOP" "$WORK/mnt"
fi
mount -o ro "$ESP_LOOP" "$WORK/mnt/boot"

# 2. UEFI boot artifacts & architecture-matched PE headers + boot identifiers
efi_bin="$WORK/mnt/boot/EFI/BOOT/$EXPECTED_EFI"
if [[ -s $efi_bin ]]; then
  efi_mach=$(pe_coff_machine "$efi_bin" || true)
  if [[ $efi_mach == "$EXPECTED_PE_MACHINE" ]]; then
    pass "UEFI removable fallback $EXPECTED_EFI present with PE machine 0x$efi_mach"
  else
    fail "$EXPECTED_EFI has wrong PE machine (expected 0x$EXPECTED_PE_MACHINE, got '${efi_mach:-non-PE}')"
  fi
else
  fail "missing expected $EXPECTED_ARCH UEFI removable fallback /boot/EFI/BOOT/$EXPECTED_EFI"
fi

entry_file="$WORK/mnt/boot/loader/entries/omarchy-cloud.conf"
if [[ -s $entry_file ]]; then
  pass "systemd-boot loader entry omarchy-cloud.conf present"
  entry_linux=$(awk '$1 == "linux" { print $2; exit }' "$entry_file")
  entry_initrd=$(awk '$1 == "initrd" { print $2; exit }' "$entry_file")
  entry_opts=$(awk '$1 == "options" { sub(/^options[[:space:]]+/, ""); print; exit }' "$entry_file")

  if [[ $entry_opts == *"root=PARTUUID=${root_partuuid}"* ]] ||
     grep -qi "root=PARTUUID=${root_partuuid}" <<<"$entry_opts"; then
    pass "loader entry root=PARTUUID matches GPT partition 2 UUID ($root_partuuid)"
  else
    fail "loader entry options do not match GPT root PARTUUID ($root_partuuid): $entry_opts"
  fi

  if [[ $EXPECTED_ARCH == aarch64 ]]; then
    if [[ $entry_opts == *"console=ttyAMA0,115200n8"* && $entry_opts == *"console=ttyS0,115200n8"* ]]; then
      pass "aarch64 kernel cmdline includes both ttyAMA0 and ttyS0 serial consoles"
    else
      fail "aarch64 kernel cmdline missing ttyAMA0 or ttyS0: $entry_opts"
    fi
  fi

  kernel_file="$WORK/mnt/boot${entry_linux}"
  if [[ -s $kernel_file ]]; then
    kern_mach=$(pe_coff_machine "$kernel_file" || true)
    if [[ $kern_mach == "$EXPECTED_PE_MACHINE" ]]; then
      if [[ $EXPECTED_ARCH == aarch64 ]]; then
        # shellcheck source=../../builder/arm64-kernel-image.sh
        source "$REPO_ROOT/builder/arm64-kernel-image.sh"
        if is_raw_arm64_kernel_image "$kernel_file"; then
          pass "kernel $entry_linux verified ARM64 EFI-stub PE image (0x$kern_mach + ARMd)"
        else
          fail "aarch64 kernel $entry_linux missing ARMd header magic"
        fi
      else
        pass "kernel $entry_linux verified $EXPECTED_ARCH EFI-stub PE image (0x$kern_mach)"
      fi
    else
      fail "kernel $entry_linux has wrong PE machine (expected 0x$EXPECTED_PE_MACHINE, got '${kern_mach:-non-PE}')"
    fi
  else
    fail "loader entry kernel missing on ESP: $entry_linux"
  fi
else
  fail "missing /boot/loader/entries/omarchy-cloud.conf"
  entry_linux=""
  entry_initrd=""
fi

# Verify /etc/fstab UUIDs match actual filesystem UUIDs
if [[ -n $root_fs_uuid ]] && grep -q "UUID=${root_fs_uuid}" "$WORK/mnt/etc/fstab"; then
  pass "/etc/fstab root UUID matches actual $root_fstype filesystem UUID"
else
  fail "/etc/fstab root UUID does not match blkid ($root_fs_uuid)"
fi
if [[ -n $esp_fs_uuid ]] && grep -q "UUID=${esp_fs_uuid}" "$WORK/mnt/etc/fstab"; then
  pass "/etc/fstab /boot UUID matches actual FAT32 ESP UUID"
else
  fail "/etc/fstab /boot UUID does not match blkid ($esp_fs_uuid)"
fi

if [[ ! -e "$WORK/mnt/boot/loader/random-seed" ]]; then
  pass "no baked /boot/loader/random-seed on ESP"
else
  fail "baked /boot/loader/random-seed found on ESP"
fi

# 3. Machine identity & account security hygiene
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

root_shadow=$(awk -F: '$1 == "root" { print $2; exit }' "$WORK/mnt/etc/shadow")
if [[ $root_shadow == '!'* || $root_shadow == '*'* ]]; then
  pass "root account is locked in /etc/shadow"
else
  fail "root account is NOT locked in /etc/shadow (field: '${root_shadow}')"
fi

if awk -F: '$2 == "" { exit 1 }' "$WORK/mnt/etc/shadow"; then
  pass "no account in /etc/shadow has an empty password field"
else
  fail "/etc/shadow contains an account with an empty password field"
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

# 5. Initramfs + builtin required-driver matrix (resolved from loader entry)
initrd=""
if [[ -n ${entry_initrd:-} && -s "$WORK/mnt/boot${entry_initrd}" ]]; then
  initrd="$WORK/mnt/boot${entry_initrd}"
fi
if [[ -n $initrd ]]; then
  expected_pkgbase="${entry_linux#/vmlinuz-}"
  kver=""
  for moddir in "$WORK/mnt"/usr/lib/modules/*; do
    if [[ -f "$moddir/pkgbase" && $(<"$moddir/pkgbase") == "$expected_pkgbase" ]]; then
      kver="${moddir##*/}"
      break
    fi
  done
  if [[ -n $kver ]]; then
    builtin_file="$WORK/mnt/usr/lib/modules/$kver/modules.builtin"
    initrd_files=$(lsinitcpio "$initrd")
    for mod in nvme ena gve virtio_blk virtio_scsi virtio_net hv_vmbus hv_storvsc hv_netvsc vkms "$root_fstype"; do
      alt="${mod//_/-}"
      if grep -Eq "/(${mod}|${alt})\.ko" "$builtin_file" 2>/dev/null ||
         grep -Eq "(^|/)(${mod}|${alt})\.ko" <<<"$initrd_files"; then
        pass "cloud driver available (builtin or initramfs): $mod"
      else
        fail "required cloud driver missing from kernel builtin & initramfs: $mod"
      fi
    done
  else
    fail "could not match /usr/lib/modules/*/pkgbase to loader kernel '$expected_pkgbase'"
  fi
else
  fail "loader-referenced initramfs missing under /boot/ (${entry_initrd:-unset})"
fi

# 6. Key cloud binaries, drop-ins, /etc/skel seeds, & enabled services
for bin in gliff-server gliff-probe Hyprland omarchy-tiny-background cloud-init growpart tailscaled seatd dhcpcd; do
  if [[ -x "$WORK/mnt/usr/bin/$bin" || -x "$WORK/mnt/usr/share/omarchy/bin/$bin" ]]; then
    pass "binary present: $bin"
  else
    fail "binary missing: $bin"
  fi
done

for bin in omarchy-cloud-tiny-setup omarchy-cloud-tiny-exec omarchy-cloud-seal omarchy-cloud-network-fallback omarchy-cloud-boot-guard; do
  if [[ -x "$WORK/mnt/usr/local/bin/$bin" ]]; then
    pass "cloud helper installed: /usr/local/bin/$bin"
  else
    fail "cloud helper missing: /usr/local/bin/$bin"
  fi
done

for grp in wheel seat video render input; do
  if grep -q "^${grp}:" "$WORK/mnt/etc/group"; then
    pass "group present: $grp"
  else
    fail "group missing: $grp"
  fi
done

# Cloud drop-ins and /etc/skel pre-seeds
if [[ -f "$WORK/mnt/etc/systemd/logind.conf.d/90-omarchy-cloud.conf" ]] &&
   grep -q '^HandlePowerKey=poweroff$' "$WORK/mnt/etc/systemd/logind.conf.d/90-omarchy-cloud.conf"; then
  pass "logind HandlePowerKey=poweroff override installed"
else
  fail "missing /etc/systemd/logind.conf.d/90-omarchy-cloud.conf with HandlePowerKey=poweroff"
fi

if [[ -f "$WORK/mnt/etc/systemd/system/omarchy-provision-hardware.service.d/10-omarchy-cloud.conf" ]] &&
   grep -q 'Before=cloud-config.service cloud-final.service' "$WORK/mnt/etc/systemd/system/omarchy-provision-hardware.service.d/10-omarchy-cloud.conf" &&
   [[ -f "$WORK/mnt/etc/systemd/system/cloud-config.service.d/10-omarchy-cloud.conf" ]] &&
   grep -q '^Requires=omarchy-provision-hardware.service$' "$WORK/mnt/etc/systemd/system/cloud-config.service.d/10-omarchy-cloud.conf" &&
   [[ -f "$WORK/mnt/etc/systemd/system/cloud-final.service.d/10-omarchy-cloud.conf" ]] &&
   grep -q '^Requires=omarchy-provision-hardware.service$' "$WORK/mnt/etc/systemd/system/cloud-final.service.d/10-omarchy-cloud.conf"; then
  pass "omarchy-provision-hardware.service required and ordered before cloud-config/cloud-final"
else
  fail "missing omarchy-provision-hardware.service Requires/Before drop-ins for cloud-config/cloud-final"
fi

if [[ -f "$WORK/mnt/etc/udev/rules.d/70-omarchy-vkms.rules" ]] &&
   grep -q 'ENV{DEVTYPE}=="drm_minor"' "$WORK/mnt/etc/udev/rules.d/70-omarchy-vkms.rules" &&
   grep -q 'SYMLINK+="dri/vkms"' "$WORK/mnt/etc/udev/rules.d/70-omarchy-vkms.rules"; then
  pass "vkms udev symlink rule (/dev/dri/vkms) installed with valid ENV{DEVTYPE} match"
else
  fail "missing or invalid /etc/udev/rules.d/70-omarchy-vkms.rules"
fi

if [[ -s "$WORK/mnt/etc/skel/.local/state/omarchy/current/theme/foot.ini" ]]; then
  pass "/etc/skel Tokyo Night foot.ini pre-seeded"
else
  fail "missing /etc/skel/.local/state/omarchy/current/theme/foot.ini"
fi

if [[ -s "$WORK/mnt/etc/skel/.local/share/keyrings/Default_keyring.keyring" ]] &&
   [[ -s "$WORK/mnt/etc/skel/.local/share/keyrings/default" ]]; then
  pass "/etc/skel unlocked passwordless GNOME keyring pre-seeded"
else
  fail "missing /etc/skel unlocked passwordless GNOME keyring"
fi

if [[ -L "$WORK/mnt/etc/systemd/system/sshdgenkeys.service" ]] &&
   [[ $(readlink "$WORK/mnt/etc/systemd/system/sshdgenkeys.service") == "/dev/null" ]]; then
  pass "sshdgenkeys.service masked so cloud-init owns SSH host keys"
else
  fail "sshdgenkeys.service is not masked to /dev/null"
fi

if [[ ! -e "$WORK/mnt/etc/systemd/network/20-cloud-dhcp.network" ]]; then
  pass "no static wildcard /etc/systemd/network/20-cloud-dhcp.network (handled dynamically per primary NIC)"
else
  fail "static wildcard /etc/systemd/network/20-cloud-dhcp.network should not be installed"
fi

# Verify mandatory systemd units are enabled via valid, non-dangling symlinks
# in an appropriate target .wants/ directory (resolving strictly inside $WORK/mnt
# so nested absolute symlinks never touch the host filesystem, and verifying the
# resolved unit filename matches the expected unit).
resolve_in_mnt() {
  local link_path="$1" expected_unit="$2"
  local cur="$link_path" target hops=0
  while [[ -L $cur ]]; do
    hops=$((hops + 1))
    (( hops <= 10 )) || return 1
    target=$(readlink "$cur") || return 1
    [[ $target != "/dev/null" ]] || return 1
    if [[ $target == /* ]]; then
      cur="$WORK/mnt$target"
    else
      cur="$(dirname -- "$cur")/$target"
    fi
  done
  [[ -f $cur && $(basename -- "$cur") == "$expected_unit" ]]
}

unit_is_enabled() {
  local unit=$1
  shift
  local mask_path="$WORK/mnt/etc/systemd/system/$unit"
  if [[ -L $mask_path && $(readlink "$mask_path") == "/dev/null" ]]; then
    return 1
  fi
  local wants_dir link_path
  for wants_dir in "$@"; do
    link_path="$WORK/mnt/etc/systemd/system/${wants_dir}/${unit}"
    if [[ -L $link_path ]] && resolve_in_mnt "$link_path" "$unit"; then
      return 0
    fi
  done
  return 1
}

check_enabled() {
  local unit=$1
  shift
  if unit_is_enabled "$unit" "$@"; then
    pass "systemd unit enabled: $unit"
  else
    fail "mandatory systemd unit NOT enabled via valid symlink: $unit (checked: $*)"
  fi
}

for unit in \
  seatd.service \
  systemd-networkd.service \
  systemd-resolved.service \
  sshd.service \
  omarchy-cloud-network-fallback.service \
  omarchy-cloud-tiny-setup.service \
  omarchy-provision-hardware.service; do
  check_enabled "$unit" multi-user.target.wants sysinit.target.wants
done

for unit in cloud-init-local.service cloud-config.service cloud-final.service; do
  check_enabled "$unit" cloud-init.target.wants multi-user.target.wants
done

if [[ -f "$WORK/mnt/usr/lib/systemd/system/cloud-init-main.service" ]]; then
  check_enabled cloud-init-main.service cloud-init.target.wants multi-user.target.wants
  check_enabled cloud-init-network.service cloud-init.target.wants multi-user.target.wants
elif [[ -f "$WORK/mnt/usr/lib/systemd/system/cloud-init.service" ]]; then
  check_enabled cloud-init.service cloud-init.target.wants multi-user.target.wants
else
  fail "no cloud-init network/main stage unit found under /usr/lib/systemd/system"
fi

tiny_user_link="$WORK/mnt/etc/systemd/user/default.target.wants/omarchy-tiny-headless.service"
if [[ -L $tiny_user_link ]] && resolve_in_mnt "$tiny_user_link" "omarchy-tiny-headless.service"; then
  pass "user unit enabled with valid target: omarchy-tiny-headless.service"
else
  fail "missing or dangling symlink for user unit omarchy-tiny-headless.service"
fi

if [[ ! -e "$WORK/mnt/usr/lib/snapper/plugins/20-omarchy-boot" ]] &&
   [[ -f "$WORK/mnt/etc/pacman.d/hooks/95-omarchy-cloud-boot-guard.hook" ]] &&
   [[ -x "$WORK/mnt/etc/skel/.config/omarchy/hooks/pre-refresh-pacman.d/10-omarchy-cloud-boot-guard" ]]; then
  pass "omarchy-boot-systemd snapper UKI marker excluded and pre-refresh/post-tx boot-guard hooks installed"
else
  fail "usr/lib/snapper/plugins/20-omarchy-boot present or boot-guard hooks missing"
fi

echo "=== Inspect Summary: $PASS_COUNT passed, $FAIL_COUNT failed ==="
(( FAIL_COUNT == 0 ))
