#!/bin/bash
#
# Snapshot create, boot, and restore on both bootloaders.
#
# On systemd-boot: creates a snapshot, mutates root, boots into the read-only
# snapshot overlay via omarchy-snapshot boot, verifies the mutation is absent,
# tests restore --cancel, restores the snapshot through the maintenance boot,
# verifies the mutation is gone with zero failed units, and round-trips back
# with restore backup.
#
# On Limine (UEFI UKI and BIOS MBR): creates a snapshot, verifies limine.conf
# lists it, mutates root, restores via limine-snapper-restore, reboots, and
# verifies the mutation is gone with zero failed units.

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

base_image_ready || { echo "No base image; run this through ./test/integration" >&2; exit 1; }

BOOT_STATE=""

reboot_same_disk() {
  stop_vm
  start_vm "$RUN_DIR/run.qcow2" "$RUN_DIR/serial.log"
  wait_for_ssh 300 failure-snapshot-reboot-timeout || return 1
  BOOT_STATE=$(ssh_guest "timeout 120 systemctl is-system-running --wait" 2>/dev/null | tr -d "\r\n" || true)
}

check_no_failed_units() {
  local label="$1"
  ssh_guest "systemctl --failed --no-legend --plain" >"$RUN_DIR/failed-units.txt" \
    || echo "could not query failed units" >"$RUN_DIR/failed-units.txt"
  check "$label" test ! -s "$RUN_DIR/failed-units.txt"
}

log "Booting installed base for snapshot test ($FIRMWARE)"
start_vm_from_base
wait_for_ssh 300 failure-snapshot-boot1
ssh_guest "timeout 120 systemctl is-system-running --wait" >/dev/null 2>&1 || true

backend=$(installed_boot_loader)
log "Detected boot backend: $backend"

if [[ $backend == "systemd-boot" ]]; then
  log "Creating snapshot via omarchy-snapshot create"
  ssh_sudo "OMARCHY_PATH=/usr/share/omarchy omarchy-snapshot create"
  snap_num=$(ssh_guest "omarchy-snapshot list | head -1 | awk '{print \$1}'" | tr -d "\r\n")
  log "Created systemd-boot snapshot #$snap_num"
  check "snapshot number is numeric (got: $snap_num)" grep -qxE "^[0-9]+$" <<<"$snap_num"
  check "snapshot entry recorded in /var/lib/omarchy/boot/entries" \
    ssh_sudo "grep -q \"^snapshot-$snap_num\" /var/lib/omarchy/boot/entries"

  ssh_sudo "echo after-snapshot > /etc/omarchy-snapshot-test-marker && sync"
  check "post-snapshot marker exists on live root" ssh_guest "test -f /etc/omarchy-snapshot-test-marker"

  log "Arming oneshot boot into snapshot #$snap_num"
  check "omarchy-snapshot boot arms snapshot #$snap_num" \
    ssh_sudo "OMARCHY_PATH=/usr/share/omarchy omarchy-snapshot boot $snap_num </dev/null"
  check "bootctl oneshot armed for snapshot #$snap_num" \
    ssh_sudo "bootctl status 2>/dev/null | grep -qi \"snapshot-$snap_num\""

  log "Rebooting into read-only snapshot #$snap_num"
  ssh_sudo "sync"
  reboot_same_disk

  cmdline=$(ssh_guest "cat /proc/cmdline")
  fstype=$(ssh_guest "findmnt -no FSTYPE /" | tr -d "\r\n")
  check "cmdline booted snapshot #$snap_num" grep -q "snapshots/$snap_num/snapshot" <<<"$cmdline"
  check "snapshot root uses overlayfs (got: $fstype)" test "$fstype" = "overlay"
  check "post-snapshot marker absent inside snapshot #$snap_num" \
    ssh_guest "test ! -e /etc/omarchy-snapshot-test-marker"

  log "Testing restore-stage and restore --cancel"
  ssh_sudo "omarchy-boot-sync restore-stage $snap_num"
  check "restore journal staged as pending" \
    ssh_sudo "grep -q \"^STATE=pending$\" /var/lib/omarchy/boot/restore/journal"
  ssh_sudo "OMARCHY_PATH=/usr/share/omarchy omarchy-snapshot restore --cancel"
  check "restore --cancel cleared journal" \
    ssh_sudo "test ! -f /var/lib/omarchy/boot/restore/journal"

  log "Staging and executing restore to snapshot #$snap_num"
  ssh_sudo "omarchy-boot-sync restore-stage $snap_num && sync"
  reboot_same_disk

  cmdline2=$(ssh_guest "cat /proc/cmdline")
  check "restored boot runs live root, not .snapshots" \
    bash -c '! grep -Fq "/.snapshots/" <<<"$1"' _ "$cmdline2"
  check "post-snapshot marker removed after restore" ssh_guest "test ! -e /etc/omarchy-snapshot-test-marker"
  check "systemd reports running after restore (got: $BOOT_STATE)" test "$BOOT_STATE" = "running"
  check_no_failed_units "no failed units after restore"
  check "backup entry exists after restore" ssh_sudo "grep -q \"^backup\" /var/lib/omarchy/boot/entries"

  log "Round-tripping back via restore backup"
  ssh_sudo "omarchy-boot-sync restore-stage backup && sync"
  reboot_same_disk
  check "restore backup brought marker back" \
    ssh_guest "grep -qx after-snapshot /etc/omarchy-snapshot-test-marker"
  check_no_failed_units "no failed units after restore backup"
else
  check "backend is limine (got: $backend)" test "$backend" = "limine"
  log "Creating snapshot on Limine ($FIRMWARE)"
  ssh_sudo "OMARCHY_PATH=/usr/share/omarchy omarchy-snapshot create"
  ssh_sudo "limine-snapper-sync" || true
  list_out=$(ssh_sudo "limine-snapper-list" 2>&1)
  snap_num=$(ssh_sudo "snapper --csvout -c root list | awk -F, 'NR>1 && \$3 ~ /^[0-9]+$/ && \$3 != 0 {n=\$3} END{print n}'" | tr -d "\r\n")
  snap_id=$(awk '/^[[:space:]]*[0-9]+[[:space:]]*\|/ { gsub(/[^0-9]/, "", $1); id=$1 } END { print id }' <<<"$list_out" | tr -d "\r\n")
  log "Created Limine snapshot: snapper=#$snap_num list_id=#${snap_id:-$snap_num}"
  check "snapper created snapshot #$snap_num" grep -qxE "^[0-9]+$" <<<"$snap_num"
  check "limine.conf lists snapshot #$snap_num" \
    ssh_sudo "grep -q \"snapshots/$snap_num/snapshot\" /boot/limine.conf"

  ssh_sudo "echo limine-after-snap > /etc/omarchy-limine-snap-marker && sync"
  check "post-snapshot marker exists on live root" ssh_guest "test -f /etc/omarchy-limine-snap-marker"

  log "Restoring Limine snapshot #${snap_id:-$snap_num} via limine-snapper-restore"
  b64=$(base64 -w0 "$ROOT/test/limine-restore.py")
  check "limine-snapper-restore succeeds" \
    ssh_sudo "echo $b64 | base64 -d >/tmp/limine-restore.py && python3 /tmp/limine-restore.py ${snap_id:-$snap_num}"
  ssh_sudo "sync"

  log "Rebooting after Limine snapshot restore"
  reboot_same_disk
  check "post-snapshot marker removed after Limine restore" \
    ssh_guest "test ! -e /etc/omarchy-limine-snap-marker"
  check "systemd reports running after Limine restore (got: $BOOT_STATE)" test "$BOOT_STATE" = "running"
  check_no_failed_units "no failed units after Limine restore"
fi

finish
