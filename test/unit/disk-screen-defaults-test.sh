#!/bin/bash
#
# The disk and mode screens are gum lists, and gum highlights the first entry,
# so the first entry is the default a user confirms with Enter. Seen on an MSI
# desktop with a GL.iNet Comet KVM attached: the disk list opened on the
# Comet's 5.7 GB USB storage and offered its 0-byte optical drive. The mode
# list opens on "Full disk install" on every disk, the common case; the
# overwrite confirmation after it names the disk.
#
# install_disk_candidates() and install_mode_choices() decide those lists, and
# the configurator calls them (checked by text below; it cannot be sourced).
# Esc on either list goes back instead of ending the install, as on the
# screens before them: 4.5.0rc2 quit the installer there.

set -uo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
LIB="$ROOT/configs/airootfs/usr/share/omarchy-iso/disk-partitioning.sh"
CONFIGURATOR="$ROOT/configs/airootfs/root/configurator"

# shellcheck source=SCRIPTDIR/../../configs/airootfs/usr/share/omarchy-iso/disk-partitioning.sh
source "$LIB"

failures=0
check() {
  local label="$1" expected="$2" actual="$3"
  if [[ $expected == "$actual" ]]; then
    printf '  ok   %s\n' "$label"
  else
    printf '  FAIL %s:\n    expected: %s\n    got:      %s\n' "$label" "$expected" "$actual"
    failures=$((failures + 1))
  fi
}

# lsblk -dbpno NAME,TYPE,SIZE,RM,TRAN on that desktop, as it printed it: the
# boot stick, the Comet's storage and optical drive, zram, two NVMe SSDs.
LSBLK_DISKS=$'/dev/sda     disk  256087425024 1 usb
/dev/sdb     disk    6156156928 1 usb
/dev/sdc     disk             0 1 usb
/dev/zram0   disk   33249296384 0
/dev/nvme1n1 disk 1000204886016 0 nvme
/dev/nvme0n1 disk 1000204886016 0 nvme'
lsblk() {
  if [[ "$*" == "-dbpno NAME,TYPE,SIZE,RM,TRAN" ]]; then
    printf '%s\n' "$LSBLK_DISKS"
    return 0
  fi
  command lsblk "$@"
}

# /sys/block/<disk>/device/type, which an MMC card has: SD or MMC.
SYSFS_BLOCK=$(mktemp -d)
trap 'rm -rf "$SYSFS_BLOCK"' EXIT
card() { mkdir -p "$SYSFS_BLOCK/$1/device"; printf '%s\n' "$2" >"$SYSFS_BLOCK/$1/device/type"; }

list() { tr '\n' ' ' | sed 's/ $//'; }

echo "==> the disk list"
check "internal disks first, no 0-byte drive, no zram, no boot medium" \
  "/dev/nvme1n1 /dev/nvme0n1 /dev/sdb" "$(install_disk_candidates /dev/sda | list)"
check "with no boot medium known" \
  "/dev/nvme1n1 /dev/nvme0n1 /dev/sda /dev/sdb" "$(install_disk_candidates "" | list)"

LSBLK_DISKS=$'/dev/sda disk 512110190592 0 sata
/dev/sdb disk 64023257088 1 usb
/dev/vda disk 34359738368 0 virtio'
check "a SATA disk before a USB stick; a virtio disk counts as internal" \
  "/dev/sda /dev/vda /dev/sdb" "$(install_disk_candidates "" | list)"

LSBLK_DISKS=$'/dev/mmcblk0 disk 31268536320 0 mmc
/dev/sda disk 128035676160 0 usb'
card mmcblk0 MMC
check "a USB disk that does not say it is removable is still external" \
  "/dev/mmcblk0 /dev/sda" "$(install_disk_candidates "" | list)"

# An SD card in a PCIe reader reports RM 0 and TRAN mmc, like an eMMC, and
# sorts before NVMe (major 179 against 259).
LSBLK_DISKS=$'/dev/mmcblk0 disk 63864569856 0 mmc
/dev/mmcblk1 disk 31268536320 0 mmc
/dev/mmcblk1boot0 disk 4194304 0 mmc
/dev/mmcblk1boot1 disk 4194304 0 mmc
/dev/nvme0n1 disk 512110190592 0 nvme'
card mmcblk0 SD
card mmcblk1 MMC
check "an SD card goes after the internal disks; an eMMC's boot areas are not offered" \
  "/dev/mmcblk1 /dev/nvme0n1 /dev/mmcblk0" "$(install_disk_candidates "" | list)"

echo "==> the mode list"
check "free space on offer: full disk still first" \
  "full_disk|free_space|other_disk" \
  "$(install_mode_choices true | paste -sd'|' -)"
check "no free-space mode on offer (BIOS, or no room)" \
  "full_disk|other_disk" \
  "$(install_mode_choices false | paste -sd'|' -)"
check "the only disk: no other disk to choose" \
  "full_disk|free_space" \
  "$(install_mode_choices true false | paste -sd'|' -)"
check "the only disk, and no free-space mode: a single choice the picker skips" \
  "full_disk" \
  "$(install_mode_choices false false | paste -sd'|' -)"
check "multi-disk on offer: after free space, before another disk" \
  "full_disk|free_space|multi_disk|other_disk" \
  "$(install_mode_choices true true true | paste -sd'|' -)"
check "multi-disk on offer without free space" \
  "full_disk|multi_disk|other_disk" \
  "$(install_mode_choices false true true | paste -sd'|' -)"
check "multi-disk needs another disk" \
  "full_disk" \
  "$(install_mode_choices false false false | paste -sd'|' -)"

echo "==> one disk is no choice"
# disk_form as the configurator defines it, with the screen it would draw
# recorded instead of shown.
eval "$(awk '/^disk_form\(\) \{/,/^\}/' "$CONFIGURATOR")"
step() { shown=true; }
gum() { shown=true; printf '%s\n' "$CHOSEN"; }
t() { printf '%s' "$1"; }
get_disk_info() { printf '%s 1TB\n' "$1"; }
findmnt() { [[ -n ${BOOT_DISK:-} ]] && echo "iso9660 $BOOT_DISK"; }
get_root_disk() { printf '%s' "${BOOT_DISK:-}"; }

LSBLK_DISKS='/dev/nvme0n1 disk 1000204886016 0 nvme'
disk="" only_disk=false shown=false
disk_form
check "the only disk is taken without a disk list" "/dev/nvme0n1 true false" "$disk $only_disk $shown"

# A second disk plugged in after the first call: the list is back, and the
# mode picker offers another disk again.
LSBLK_DISKS=$'/dev/nvme0n1 disk 1000204886016 0 nvme\n/dev/sda disk 512110190592 0 sata'
disk="" shown=false CHOSEN="/dev/sda 512GB"
disk_form
check "two disks show the list again" "/dev/sda false true" "$disk $only_disk $shown"

LSBLK_DISKS='/dev/sda disk 64023257088 1 usb'
status=0
( BOOT_DISK=/dev/sda; abort() { printf '%s' "$1" >"$SYSFS_BLOCK/aborted"; exit 3; }; disk_form ) || status=$?
check "no disk but the boot medium ends the install, saying why" "3 disk.none" \
  "$status $(cat "$SYSFS_BLOCK/aborted" 2>/dev/null)"

# With img_loop, lsblk can't see the filesystem behind the live ISO.
# Exercise the real parent walk before the one-disk shortcut runs.
media_choice() (
  local boot=$1 loop_id=$2 fstype=${3:-iso9660}
  eval "$(awk '/^get_root_disk\(\) \{/,/^\}/' "$CONFIGURATOR")"
  findmnt() { echo "$fstype $boot"; }
  readlink() {
    case "${!#}" in
      /dev/block/8:2) echo /dev/sda2 ;;
      /dev/block/254:0 | /dev/mapper/ventoy) echo /dev/dm-0 ;;
      /dev/mapper/raid) echo /dev/dm-1 ;;
      *) echo "${!#}" ;;
    esac
  }
  losetup() { [[ $* == *BACK-MAJ:MIN* ]] && echo "$loop_id"; }
  lsblk() {
    case "$*" in
      "-dbpno NAME,TYPE,SIZE,RM,TRAN") printf '%s\n' "$LSBLK_DISKS" ;;
      "-srno TYPE,PATH -- /dev/loop0") echo "loop /dev/loop0" ;;
      "-srno TYPE,PATH -- /dev/sda2") printf 'part /dev/sda2\ndisk /dev/sda\n' ;;
      "-srno TYPE,PATH -- /dev/dm-0") printf 'dm /dev/mapper/ventoy\npart /dev/sda1\ndisk /dev/sda\n' ;;
      "-srno TYPE,PATH -- /dev/dm-1") printf 'dm /dev/mapper/raid\npart /dev/sda1\ndisk /dev/sda\npart /dev/sdb1\ndisk /dev/sdb\n' ;;
      *) return 1 ;;
    esac
  }
  abort() { echo "$1"; exit 0; }
  step() { echo unexpected-menu; exit 1; }
  disk="" only_disk=false
  disk_form
  echo "$disk $only_disk"
)

LSBLK_DISKS='/dev/sda disk 64000000000 1 usb'
check "a loop-backed installer alone has no target" "disk.none" "$(media_choice /dev/loop0 8:2)"
LSBLK_DISKS+=$'\n/dev/nvme0n1 disk 1000204886016 0 nvme'
check "the other disk is the only target" "/dev/nvme0n1 true" "$(media_choice /dev/loop0 8:2)"
check "an unresolved loop stops selection" "disk.none" "$(media_choice /dev/loop0 '')"
check "direct boot still excludes the USB disk" "/dev/nvme0n1 true" "$(media_choice /dev/sda2 '')"
check "Ventoy device-mapper boot excludes the USB disk" "/dev/nvme0n1 true" "$(media_choice /dev/mapper/ventoy '')"
check "loop backed by device-mapper excludes the USB disk" "/dev/nvme0n1 true" "$(media_choice /dev/loop0 254:0)"
check "multi-disk device-mapper stops selection" "disk.none" "$(media_choice /dev/mapper/raid '')"

LSBLK_DISKS='/dev/nvme0n1 disk 1000204886016 0 nvme'
for fs in nfs nfs4; do
  check "$fs boot has no local disk to exclude" "/dev/nvme0n1 true" \
    "$(media_choice server:/run/archiso/bootmnt '' "$fs")"
done
check "an unknown local source still stops selection" "disk.none" "$(media_choice /dev/missing '')"
check "multiple mounts cannot hide a local source" "disk.none" \
  "$(media_choice $'server:/export\niso9660 /dev/sda2' '' nfs)"

echo "==> multi-disk selection"
# multi_disk_form as the configurator defines it: a gum multiselect over the
# other disks, then one confirmation for all of them.
eval "$(awk '/^multi_disk_form\(\) \{/,/^\}/' "$CONFIGURATOR")"
confirm_install() { return 0; }
shared_esp_warning() { return 0; }
LSBLK_DISKS=$'/dev/nvme0n1 disk 1000204886016 0 nvme\n/dev/sda disk 512110190592 0 sata\n/dev/sdb disk 107374182400 0 sata'
disk=/dev/nvme0n1
CHOSEN=$'/dev/sda 512GB\n/dev/sdb 100GB'
multi_disk_disks=()
multi_disk_form
check "the multiselect keeps every chosen disk" "/dev/sda /dev/sdb" "${multi_disk_disks[*]}"

CHOSEN=""
multi_disk_disks=()
status=0
multi_disk_form || status=$?
check "an empty multiselect goes back" "1 []" "$status [${multi_disk_disks[*]:-}]"

OMARCHY_FORM_BACK=1
OMARCHY_FORM_SIGNAL=130
gum() { return 130; }
status=0
( abort() { echo abort; exit 3; }; multi_disk_form ) || status=$?
check "Ctrl+C on the extra-disk picker ends the install" "3" "$status"

echo "==> the configurator calls them"
check "disk list from install_disk_candidates (disk and multi-disk screens)" "2" \
  "$(grep -v '^\s*#' "$CONFIGURATOR" | grep -c 'install_disk_candidates "\$exclude_disk"')"
check "mode list from install_mode_choices" "1" \
  "$(grep -v '^\s*#' "$CONFIGURATOR" | grep -c 'install_mode_choices "\$free_space_offered"')"
check "Esc on the disk or mode list does not end the install" "0" \
  "$(grep -E 't (disk|mode)\.header' "$CONFIGURATOR" | grep -c '|| abort')"
check "Esc on the mode list goes back to the disk list" "1" \
  "$(grep -v '^\s*#' "$CONFIGURATOR" | grep -c 'install_mode="other_disk"')"

if ((failures > 0)); then
  echo "FAIL: $failures check(s) failed"
  exit 1
fi
echo "ok: the disk and mode screens open on full disk and go back on Esc"
