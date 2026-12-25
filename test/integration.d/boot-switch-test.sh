#!/bin/bash
#
# Live Limine -> systemd-boot migration (omarchy-boot-switch) followed by
# opt-in UEFI Secure Boot activation on the migrated machine.
#
# Designed for the UEFI Limine (uki) variant:
#   Subtest A: stage a trial switch, then revert and confirm Limine boots.
#   Subtest B: take a pre-switch Limine snapshot, run the two-boot switch
#     (trial -> promoted -> active, Limine removed), then enable Secure Boot
#     under SMM OVMF + swtpm TPM 2.0 + Intel IOMMU and assert 14/14 status.

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

if [[ $FIRMWARE != "uefi" ]]; then
  log "boot-switch is UEFI-only; skipping under $FIRMWARE"
  exit 0
fi

base_image_ready || { echo "No base image; run this through ./test/integration" >&2; exit 1; }

SECBOOT_CODE="/usr/share/edk2/x64/OVMF_CODE.secboot.4m.fd"
FRESH_VARS="/usr/share/edk2/x64/OVMF_VARS.4m.fd"
TPM_DIR=$(mktemp -d /tmp/swtpm-switch.XXXXXX)

stop_sb_vm() {
  stop_vm || true
  if [[ -f $TPM_DIR/swtpm.pid ]]; then
    local pid i
    pid=$(cat "$TPM_DIR/swtpm.pid")
    kill "$pid" 2>/dev/null || true
    for ((i = 0; i < 40; i++)); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.05
    done
    kill -9 "$pid" 2>/dev/null || true
    rm -f "$TPM_DIR/swtpm.pid" "$TPM_DIR/swtpm.sock"
  fi
}

cleanup_switch() {
  local status=$?
  stop_sb_vm
  rm -rf "$TPM_DIR"
  cleanup || true
  return "$status"
}
trap cleanup_switch EXIT

start_sb_vm() {
  local disk="$1" vars="$2"
  stop_sb_vm
  rm -f "$QMP_SOCK" "$PIDFILE"
  rm -f "$TPM_DIR/swtpm.sock" "$TPM_DIR/swtpm.pid"
  swtpm socket --tpmstate "dir=$TPM_DIR" \
    --ctrl "type=unixio,path=$TPM_DIR/swtpm.sock" \
    --tpm2 --daemon --pid "file=$TPM_DIR/swtpm.pid"
  local i
  for ((i = 0; i < 50; i++)); do
    [[ -S $TPM_DIR/swtpm.sock ]] && break
    sleep 0.1
  done
  [[ -S $TPM_DIR/swtpm.sock ]] || { echo "swtpm failed to start" >&2; return 1; }
  SERIAL_LOG="$RUN_DIR/serial.log"
  : >"$SERIAL_LOG"
  qemu-system-x86_64 \
    -cpu host -enable-kvm -machine q35,accel=kvm,smm=on,kernel-irqchip=split \
    -global "driver=cfi.pflash01,property=secure,value=on" \
    -device "intel-iommu,intremap=on,caching-mode=on" \
    -smp "$(nproc)" -m "$MEMORY" \
    -drive "if=pflash,format=raw,readonly=on,file=$SECBOOT_CODE" \
    -drive "if=pflash,format=raw,file=$vars" \
    -chardev "socket,id=chrtpm,path=$TPM_DIR/swtpm.sock" \
    -tpmdev "emulator,id=tpm0,chardev=chrtpm" \
    -device "tpm-tis,tpmdev=tpm0" \
    -drive "file=$disk,format=qcow2,if=none,id=drive0${DISK_CACHE:+,cache=$DISK_CACHE},discard=unmap" \
    -device virtio-blk-pci,drive=drive0,bootindex=1 \
    -device virtio-vga -display none \
    -usb -device usb-tablet \
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22" \
    -device virtio-net-pci,netdev=net0 \
    -qmp "unix:$QMP_SOCK,server,nowait" \
    -serial "file:$SERIAL_LOG" \
    -pidfile "$PIDFILE" -daemonize
}

check_no_failed_units() {
  local label="$1"
  ssh_guest "systemctl --failed --no-legend --plain" >"$RUN_DIR/failed-units.txt" \
    || echo "could not query failed units" >"$RUN_DIR/failed-units.txt"
  check "$label" test ! -s "$RUN_DIR/failed-units.txt"
}

boot_current() {
  ssh_sudo "efibootmgr | sed -n 's/^BootCurrent: //p'" | tr -d "\r\n"
}

# --- Subtest A: stage trial -> revert -> reboot on Limine ---
log "Subtest A: omarchy-boot-switch --yes then revert"
start_vm_from_base
wait_for_ssh 300 failure-switch-a-boot1
ssh_guest "timeout 120 systemctl is-system-running --wait" >/dev/null 2>&1 || true

backend0=$(installed_boot_loader)
if [[ $backend0 != "limine" && ${BOOT_LOADER:-} != "limine" ]]; then
  log "boot-switch skipped: base install uses $backend0 (set OMARCHY_INTEGRATION_BOOT_LOADER=limine to test switching)"
  finish
  exit 0
fi
check "starts on limine (got: $backend0)" test "$backend0" = "limine"
if ! ssh_guest "command -v omarchy-boot-switch >/dev/null"; then
  if [[ ${OMARCHY_INTEGRATION_EXPECTED_LOADER:-} == "systemd-boot" ]]; then
    check "omarchy-boot-switch is installed" false
    finish
    exit 1
  fi
  log "boot-switch skipped: ISO predates omarchy-boot-switch"
  finish
  exit 0
fi

orig_boot_current=$(boot_current)
check "omarchy-boot-switch --check passes" ssh_sudo "omarchy-boot-switch --check"
check "omarchy-boot-switch --yes stages trial" ssh_sudo "omarchy-boot-switch --yes"
check "phase is trial" ssh_sudo "grep -q \"^phase=trial$\" /var/lib/omarchy/boot/state"
check "omarchy-boot-switch revert succeeds" ssh_sudo "omarchy-boot-switch revert"
check "still on limine after revert" test "$(installed_boot_loader)" = "limine"
ssh_sudo "sync"

stop_vm
start_vm "$RUN_DIR/run.qcow2" "$RUN_DIR/serial.log"
wait_for_ssh 300 failure-switch-a-reboot
reverted_boot_current=$(boot_current)
check "boots cleanly on limine after revert" test "$(installed_boot_loader)" = "limine"
check "firmware BootCurrent matches pre-switch Limine entry ($orig_boot_current vs $reverted_boot_current)" \
  test -n "$orig_boot_current" -a "$reverted_boot_current" = "$orig_boot_current"
stop_vm

# --- Subtest B: two-boot switch (trial -> promoted -> active) + Secure Boot ---
log "Subtest B: Limine -> systemd-boot two-boot switch"
rm -f "$RUN_DIR/run.qcow2" "$RUN_DIR/OVMF_VARS.4m.fd"
start_vm_from_base
wait_for_ssh 300 failure-switch-b-boot1
ssh_guest "timeout 120 systemctl is-system-running --wait" >/dev/null 2>&1 || true

ssh_sudo "OMARCHY_PATH=/usr/share/omarchy omarchy-snapshot create"
check "omarchy-boot-switch --yes stages trial" ssh_sudo "omarchy-boot-switch --yes"
ssh_sudo "sync"

log "Reboot 1 (trial boot via BootNext into systemd-boot)"
stop_vm
start_vm "$RUN_DIR/run.qcow2" "$RUN_DIR/serial.log"
wait_for_ssh 300 failure-switch-b-trial
state1=$(ssh_guest "timeout 120 systemctl is-system-running --wait" 2>/dev/null | tr -d "\r\n" || true)
check "systemd reports running after trial boot (got: $state1)" test "$state1" = "running"
phase1=$(ssh_sudo "sed -n 's/^phase=//p' /var/lib/omarchy/boot/state | tail -1" | tr -d "\r\n")
check "phase moved to promoted after trial boot (got: $phase1)" test "$phase1" = "promoted"
ssh_sudo "sync"

log "Reboot 2 (promoted boot via BootOrder -> active and Limine removed)"
stop_vm
start_vm "$RUN_DIR/run.qcow2" "$RUN_DIR/serial.log"
wait_for_ssh 300 failure-switch-b-active
state2=$(ssh_guest "timeout 120 systemctl is-system-running --wait" 2>/dev/null | tr -d "\r\n" || true)
check "systemd reports running after active boot (got: $state2)" test "$state2" = "running"
phase2=$(ssh_sudo "sed -n 's/^phase=//p' /var/lib/omarchy/boot/state | tail -1" | tr -d "\r\n")
backend2=$(installed_boot_loader)
check "backend is now systemd-boot (got: $backend2)" test "$backend2" = "systemd-boot"
check "phase is now active (got: $phase2)" test "$phase2" = "active"
check "limine package removed" ssh_guest "! pacman -Qq limine >/dev/null 2>&1"
check_no_failed_units "no failed units after switch"

log "Enabling Secure Boot on the Limine-switched machine"
for attempt in 1 2 3; do
  ssh_sudo "OMARCHY_ALLOW_DIRECT_PACMAN=1 pacman -Sy --noconfirm --needed omarchy-boot-secure sbctl sbsigntools systemd-boot-omarchy-signed" && break
  [[ $attempt -lt 3 ]] || { echo "pacman failed after 3 attempts" >&2; exit 1; }
  sleep 10
done
ssh_sudo "sync"
stop_vm

cp "$FRESH_VARS" "$RUN_DIR/sb-vars.fd"
start_sb_vm "$RUN_DIR/run.qcow2" "$RUN_DIR/sb-vars.fd"
wait_for_ssh 300 failure-switch-sb-setup
ssh_guest "timeout 120 systemctl is-system-running --wait" >/dev/null 2>&1 || true

check "omarchy-boot-secure --check passes on switched machine" ssh_sudo "omarchy-boot-secure --check"
check "omarchy-boot-secure enable --yes succeeds on switched machine" ssh_sudo "omarchy-boot-secure enable --yes"
ssh_sudo "sync"

start_sb_vm "$RUN_DIR/run.qcow2" "$RUN_DIR/sb-vars.fd"
wait_for_ssh 300 failure-switch-sb-enforcing
sb_state=$(ssh_guest "timeout 120 systemctl is-system-running --wait" 2>/dev/null | tr -d "\r\n" || true)
check "systemd reports running on enforcing Secure Boot (got: $sb_state)" test "$sb_state" = "running"
sb_out=""
sb_rc=0
sb_out=$(ssh_sudo "omarchy-boot-secure status" 2>&1) || sb_rc=$?
printf "%s\n" "$sb_out"
check "omarchy-boot-secure status 14/14 PASS on Limine-switched machine" test "$sb_rc" -eq 0
check_no_failed_units "no failed units on enforcing Secure Boot"

finish
