#!/bin/bash
#
# Everyday boot: boots the installed system a second time and records how
# long it takes to answer SSH and what systemd-analyze reports, then asserts
# that systemd finished starting with no failed units, no coredumps, and no
# unexpected kernel errors in dmesg. CI reports these next
# to the install time, so a change that slows booting shows up in its PR.

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

base_image_ready || { echo "No base image; run this through ./test/integration" >&2; exit 1; }

log "Booting the installed system"
boot_started=$(date +%s%N)
start_vm_from_base
if ! wait_for_ssh 300 failure-boot-ssh-timeout; then
  # The console screenshot is saved; the serial log shows what the firmware,
  # loader and kernel printed, which a screenshot of a hung boot often lacks.
  echo "--- last lines of the serial console ---" >&2
  tail -n 40 "$RUN_DIR/serial.log" >&2 2>/dev/null || true
  exit 1
fi
boot_ms=$((($(date +%s%N) - boot_started) / 1000000))
# Coarse: wait_for_ssh polls every 2 s. systemd-analyze below has the exact
# firmware, loader, kernel and userspace split.
log "SSH answered within ${boot_ms} ms of power-on"

# --wait returns once startup has finished, so systemd-analyze has final
# numbers and a unit that fails late in boot is still counted. It exits
# non-zero for "degraded"; keep the answer so the diagnostics below are still
# collected and the assertion reports it.
state=$(ssh_guest "timeout 120 systemctl is-system-running --wait" 2>/dev/null | tr -d '\r' || true)
ssh_guest "systemd-analyze" >"$RUN_DIR/systemd-analyze.txt" 2>/dev/null || true
ssh_guest "systemd-analyze blame --no-pager | head -n 20" >"$RUN_DIR/systemd-analyze-blame.txt" 2>/dev/null || true
# A query that fails must not read as "no failed units".
ssh_guest "systemctl --failed --no-legend --plain" >"$RUN_DIR/failed-units.txt" 2>/dev/null ||
  echo "could not query failed units over SSH" >"$RUN_DIR/failed-units.txt"
printf '{"boot_to_ssh_ms": %d, "system_state": "%s"}\n' "$boot_ms" "$state" >"$RUN_DIR/boot-timing.json"

check "systemd reports the system running (got: ${state:-nothing})" test "$state" = running
check "no failed units" test ! -s "$RUN_DIR/failed-units.txt"

collect_guest_coredumps "$RUN_DIR/coredumps.txt"
collect_guest_dmesg_errors "$RUN_DIR/dmesg-errors.raw.txt" "$RUN_DIR/dmesg-errors.txt"
check "no coredumps" test ! -s "$RUN_DIR/coredumps.txt"
if [[ -s $RUN_DIR/coredumps.txt ]]; then
  echo "--- coredumps ---" >&2
  cat "$RUN_DIR/coredumps.txt" >&2
fi
check "no unexpected kernel errors in dmesg" test ! -s "$RUN_DIR/dmesg-errors.txt"
if [[ -s $RUN_DIR/dmesg-errors.txt ]]; then
  echo "--- dmesg errors ---" >&2
  cat "$RUN_DIR/dmesg-errors.txt" >&2
fi
# The installer encrypts in 4096-byte sectors, btrfs's own block size
# (orchestrator/luks_calibration.py); a volume formatted with 512 keeps them.
# A released ISO may predate how this tree's installer formats LUKS, so its
# install is not held to it.
if [[ $RELEASE_ISO != true ]]; then
  ssh_sudo 'cryptsetup luksDump "$(blkid -t TYPE=crypto_LUKS -o device | head -n 1)"' \
    >"$RUN_DIR/luks-dump.txt" 2>/dev/null || true
  sector=$(awk '$1 == "sector:" { print $2; exit }' "$RUN_DIR/luks-dump.txt")
  check "the root's LUKS sectors are 4096 bytes (got: ${sector:-nothing})" test "$sector" = 4096

  cipher=$(awk '$1 == "cipher:" { print $2; exit }' "$RUN_DIR/luks-dump.txt")
  key_bits=$(awk '$1 == "Key:" { print $2; exit }' "$RUN_DIR/luks-dump.txt")
  guest_has_aes=false
  if ssh_guest 'grep -qE "^(flags|Features)[[:space:]]*:.*\baes\b" /proc/cpuinfo'; then
    guest_has_aes=true
  fi
  if [[ ",$CPU_FLAGS," == *,-aes,* ]]; then
    check "the guest CPU has no AES flag in /proc/cpuinfo" test "$guest_has_aes" = false
  fi
  if [[ $guest_has_aes == true ]]; then
    check "the root's LUKS cipher is aes-xts-plain64 with hardware AES (got: ${cipher:-nothing})" \
      test "$cipher" = aes-xts-plain64
    check "the root's LUKS key size is 512 bits for AES-XTS (got: ${key_bits:-nothing})" \
      test "$key_bits" = 512
  else
    check "the root's LUKS cipher is xchacha12,aes-adiantum-plain64 without hardware AES (got: ${cipher:-nothing})" \
      test "$cipher" = xchacha12,aes-adiantum-plain64
    check "the root's LUKS key size is 256 bits for Adiantum (got: ${key_bits:-nothing})" \
      test "$key_bits" = 256
  fi

  # TRIM has to reach the drive through dm-crypt, which drops every discard
  # unless the mapping allows them (omacom/omarchy#5332). The installer stores
  # allow-discards in the LUKS2 header, so every activation applies it; the
  # live table shows it took effect, the root then advertises a discard
  # granularity, and btrfs turns on discard=async by itself only for a device
  # that does. The VM's virtio disk accepts discards, so each of these fails
  # only when the encryption layer blocks them.
  ssh_sudo 'root=$(findmnt -no SOURCE / | sed "s/\[.*//"); echo "source $root"
    echo "table $(dmsetup table "${root#/dev/mapper/}")"
    echo "granularity $(lsblk -dno DISC-GRAN "$root" | tr -d " ")"
    echo "options $(findmnt -no OPTIONS /)"' >"$RUN_DIR/trim.txt" 2>/dev/null || true
  flags=$(awk '$1 == "Flags:" { $1 = ""; print; exit }' "$RUN_DIR/luks-dump.txt" | xargs)
  granularity=$(awk '$1 == "granularity" { print $2 }' "$RUN_DIR/trim.txt")
  check "the root's LUKS2 header allows discards (flags: ${flags:-none})" grep -qw allow-discards <<<"$flags"
  check "the open root mapping passes discards (dm-crypt allow_discards)" grep -q '^table .* allow_discards' "$RUN_DIR/trim.txt"
  check "the root advertises a discard granularity (got: ${granularity:-nothing})" test -n "$granularity" -a "$granularity" != 0B
  check "btrfs discards freed space on the root (discard=async)" grep -q '^options .*discard=async' "$RUN_DIR/trim.txt"
fi

# Every command in test/required-commands.txt exists on the installed system.
required_commands="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/required-commands.txt"
missing=$(grep -v '^#\|^$' "$required_commands" | ssh_guest 'while read -r c; do command -v "$c" >/dev/null 2>&1 || echo "$c"; done' 2>/dev/null)
check "every command in test/required-commands.txt exists on the installed system${missing:+ (missing: ${missing//$'\n'/ })}" \
  test -z "$missing"

# Verify the machine booted through the bootloader matching its firmware
# (Limine BIOS/MBR under --bios; systemd-boot or Limine EFI under UEFI) in the
# same boot, after systemd-analyze and failed units are already recorded.
check_firmware_boot() {
  check "installed system is reachable (it booted, not the install medium)" \
    ssh_guest "test ! -e /run/archiso"

  ssh_sudo "find /boot -maxdepth 3 -print" >"$RUN_DIR/boot-tree.txt" 2>/dev/null || true

  # /boot is a root-only FAT mount, so its contents are checked with sudo.
  if [[ $FIRMWARE == bios ]]; then
    check "booted in legacy BIOS mode (no EFI runtime)" \
      ssh_guest "test ! -d /sys/firmware/efi"
    check "Limine BIOS stage is installed under /boot" \
      ssh_sudo "test -f /boot/limine/limine-bios.sys"
    check "Limine's boot code is in the disk's MBR" \
      ssh_sudo "dd if=$TARGET_DISK bs=512 count=2048 2>/dev/null | grep -qa -i limine"
  else
    check "booted in UEFI mode (EFI runtime present)" \
      ssh_guest "test -d /sys/firmware/efi"
    local loader
    loader=$(installed_boot_loader)
    if [[ -n $EXPECTED_LOADER ]]; then
      check "the install boots $EXPECTED_LOADER, the loader it was meant to (it boots $loader)" \
        test "$loader" == "$EXPECTED_LOADER"
    fi
    if [[ $loader == "limine" ]]; then
      check "a Limine EFI binary is on the ESP" \
        ssh_sudo "test -e /boot/EFI/limine/limine_${EFI_ARCH}.efi -o -e /boot/EFI/BOOT/BOOT${EFI_ARCH_UPPER}.EFI"
      check "efibootmgr has a Limine entry" \
        ssh_sudo "efibootmgr | grep -qi limine"
    else
      check "systemd-boot is on the ESP" \
        ssh_sudo "test -s /boot/EFI/systemd/systemd-boot${EFI_ARCH}.efi -a -s /boot/EFI/BOOT/BOOT${EFI_ARCH_UPPER}.EFI"
      check "efibootmgr has an Omarchy Boot entry, first in the boot order" \
        ssh_sudo "efibootmgr | awk '/^BootOrder:/ { split(\$2, order, \",\") } /Omarchy Boot/ { sub(/^Boot/, \"\", \$1); sub(/\\*\$/, \"\", \$1); entry = \$1 } END { exit !(entry != \"\" && order[1] == entry) }'"
      check "systemd-boot started this boot" \
        ssh_sudo "bootctl status 2>/dev/null | grep -q 'Product: systemd-boot'"
      check "the boot store is mounted and the switch state is active" \
        ssh_sudo "findmnt -n /var/lib/omarchy/boot >/dev/null && grep -qx phase=active /var/lib/omarchy/boot/state"
    fi
  fi
}

check_firmware_boot

if [[ ${DISK_BUS:-virtio} == nvme ]]; then
  boot_src=$(ssh_guest "findmnt -no SOURCE /boot" 2>/dev/null | tr -d '\r\n' || true)
  luks_dev=$(ssh_sudo 'blkid -t TYPE=crypto_LUKS -o device | head -n 1' 2>/dev/null | tr -d '\r\n' || true)
  check "NVMe install mounted /boot from ${TARGET_DISK}p1 (got: ${boot_src:-nothing})" test "$boot_src" = "${TARGET_DISK}p1"
  check "NVMe install encrypted ${TARGET_DISK}p2 (got: ${luks_dev:-nothing})" test "$luks_dev" = "${TARGET_DISK}p2"
fi
if [[ $GUEST_USER != omarchy ]]; then
  got_user=$(ssh_guest 'id -un' 2>/dev/null | tr -d '\r\n' || true)
  got_uid=$(ssh_guest 'id -u' 2>/dev/null | tr -d '\r\n' || true)
  got_home=$(ssh_guest 'printf %s "$HOME"' 2>/dev/null | tr -d '\r\n' || true)
  check "custom user account is $GUEST_USER (got: ${got_user:-nothing})" test "$got_user" = "$GUEST_USER"
  check "custom user $GUEST_USER has UID 1000 (got: ${got_uid:-nothing})" test "$got_uid" = 1000
  check "custom user home is /home/$GUEST_USER (got: ${got_home:-nothing})" test "$got_home" = "/home/$GUEST_USER"
  check "default /home/omarchy was not created for custom user $GUEST_USER" ssh_guest 'test ! -e /home/omarchy'
fi

capture_console "success-boot"

stop_vm
finish
