#!/bin/bash
#
# End-to-end UEFI Secure Boot verification under real SMM-enforced OVMF,
# swtpm TPM 2.0, and Intel VT-d IOMMU.
#
# Exercises all omarchy-boot-secure paths with zero mocks:
#   1. Setup Mode -> enforcing Secure Boot (14/14 status, verify, idempotency)
#   2. User Mode with existing sbctl keys (--custom --append --partial db)
#   3. Real OVMF rejection of unsigned ESP kernel, sbctl sign -s tracking and
#      cleanup, custom /etc/initcpio/post/sbctl refusal, DKMS/pending-restore/
#      no-TPM/no-IOMMU/enforcing-disable refusals
#   4. Signed snapshot create, boot, and restore under enforcing Secure Boot,
#      unsigned snapshot refusal, and factory-reset refusal
#   5. Windows Boot Manager on ESP preserving EFI/BOOT/BOOTX64.EFI
#   6. Normal disable --yes back to UKIs and disable --yes --force
#
# After Prep builds the base overlay, independent overlays run in two parallel
# waves (bounded by host CPU and RAM): Wave 1 runs SB-1, SB-2, SB-5, and the
# SB-3 no-TPM/no-IOMMU preflight checks against Prep; Wave 2 runs SB-4,
# SB-3 enforcing, SB-6a, and SB-6b against SB-1's enforcing overlay.

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

if [[ $FIRMWARE != "uefi" ]]; then
  log "secure-boot is UEFI-only; skipping under $FIRMWARE"
  exit 0
fi

base_image_ready || { echo "No base image; run this through ./test/integration" >&2; exit 1; }

SECBOOT_CODE="/usr/share/edk2/x64/OVMF_CODE.secboot.4m.fd"
FRESH_VARS="/usr/share/edk2/x64/OVMF_VARS.4m.fd"
TPM_DIR=$(mktemp -d /tmp/swtpm-sb.XXXXXX)
SB_RUN_DIR="$RUN_DIR"
SB_BASE_PORT="$SSH_PORT"
SB_SMP=$(nproc)
WAVE_PIDS=()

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

cleanup_sb() {
  local status=$? pid
  for pid in "${WAVE_PIDS[@]}"; do
    kill "$pid" 2>/dev/null || true
    pkill -P "$pid" 2>/dev/null || true
  done
  for pid in "${WAVE_PIDS[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
  stop_sb_vm
  rm -rf "$TPM_DIR"
  cleanup || true
  return "$status"
}
trap cleanup_sb EXIT

start_sb_vm() {
  local disk="$1" vars="$2" mode="${3:-secboot}" label="${4:-sb}"
  stop_sb_vm
  rm -f "$QMP_SOCK" "$PIDFILE"

  local extra=(-global "driver=cfi.pflash01,property=secure,value=on")
  if [[ $mode != "noiommu" ]]; then
    extra+=(-device "intel-iommu,intremap=on,caching-mode=on")
  fi
  if [[ $mode != "notpm" ]]; then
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
    extra+=(
      -chardev "socket,id=chrtpm,path=$TPM_DIR/swtpm.sock"
      -tpmdev "emulator,id=tpm0,chardev=chrtpm"
      -device "tpm-tis,tpmdev=tpm0"
    )
  fi

  SERIAL_LOG="$RUN_DIR/serial-$label.log"
  : >"$SERIAL_LOG"
  qemu-system-x86_64 \
    -cpu host -enable-kvm -machine q35,accel=kvm,smm=on,kernel-irqchip=split \
    -smp "$SB_SMP" -m "$MEMORY" \
    -drive "if=pflash,format=raw,readonly=on,file=$SECBOOT_CODE" \
    -drive "if=pflash,format=raw,file=$vars" \
    "${extra[@]}" \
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

boot_sb() {
  local disk="$1" vars="$2" mode="${3:-secboot}" label="${4:-sb}"
  start_sb_vm "$disk" "$vars" "$mode" "$label"
  wait_for_ssh 300 "failure-$label" || return 1
  ssh_guest "timeout 120 systemctl is-system-running --wait" >/dev/null 2>&1 || true
}

efivar_byte() {
  local var="$1"
  ssh_sudo "od -An -t u1 -j 4 -N 1 /sys/firmware/efi/efivars/$var | tr -d '[:space:]'" | tr -d "\r\n"
}

clone_prep() {
  local name="$1" dest="${2:-$RUN_DIR}"
  qemu-img create -f qcow2 -b "$PREP_DISK" -F qcow2 "$dest/$name.qcow2" >/dev/null
  cp "$FRESH_VARS" "$dest/$name-vars.fd"
}

check_sb_status() {
  local label="$1" out="" rc=0
  out=$(ssh_sudo "omarchy-boot-secure status" 2>&1) || rc=$?
  printf "%s\n" "$out"
  check "$label" test "$rc" -eq 0
}

sb_worker_limit() {
  local cpus mem_mb by_cpu by_mem limit
  cpus=$(nproc)
  mem_mb=$(awk '/^MemAvailable:/ { print int($2 / 1024); exit }' /proc/meminfo 2>/dev/null || echo 8192)
  by_cpu=$((cpus / 4))
  by_mem=$((mem_mb / 5120))
  limit=$by_cpu
  if ((by_mem < limit)); then limit=$by_mem; fi
  if ((limit < 1)); then limit=1; fi
  if ((limit > 4)); then limit=4; fi
  echo "$limit"
}

# Run independent SB_* workers concurrently (bounded by sb_worker_limit). Each
# worker gets its own RUN_DIR, QMP_SOCK, PIDFILE, TPM_DIR, and SSH_PORT, logs
# to $SB_RUN_DIR/<name>.log, and folds FAILURES/KNOWN_FAILURES back in order.
run_sb_wave() {
  local workers slot=0 spec name fn wdir wlog pid rc f kf i
  workers=$(sb_worker_limit)
  local names=() pids=()
  WAVE_PIDS=()

  for spec in "$@"; do
    name="${spec%%:*}"
    fn="${spec#*:}"
    slot=$((slot + 1))

    while ((${#WAVE_PIDS[@]} >= workers)); do
      wait -n 2>/dev/null || true
      local alive=()
      for pid in "${WAVE_PIDS[@]}"; do
        kill -0 "$pid" 2>/dev/null && alive+=("$pid")
      done
      WAVE_PIDS=("${alive[@]}")
    done

    wdir="$SB_RUN_DIR/$name"
    wlog="$SB_RUN_DIR/$name.log"
    mkdir -p "$wdir"
    (
      RUN_DIR="$wdir"
      QMP_SOCK=$(mktemp -u "${TMPDIR:-/tmp}/omarchy-sb-${name}.XXXXXX.sock")
      PIDFILE="$RUN_DIR/qemu.pid"
      TPM_DIR=$(mktemp -d "/tmp/swtpm-sb-${name}.XXXXXX")
      SSH_PORT=$((SB_BASE_PORT + slot * 10))
      SB_SMP=$((workers > 1 ? 4 : $(nproc)))
      if ((workers > 1 && MEMORY > 4096)); then MEMORY=4096; fi
      FAILURES=0
      KNOWN_FAILURES=0
      WAVE_PIDS=()
      # shellcheck disable=SC2034 # checked by base-test.sh helpers
      NO_PREVIEW=true
      trap 'exit 143' TERM
      trap '
        rc=$?
        stop_sb_vm
        rm -rf "$TPM_DIR"
        rm -f "$QMP_SOCK" "$RUN_DIR/.screen.ppm" "$RUN_DIR/.screen.png" "$RUN_DIR/.capture.ppm"
        if [[ ${OMARCHY_INTEGRATION_KEEP_DISKS:-0} != 1 ]] && { ((rc == 0 && FAILURES == 0)) || [[ ${OMARCHY_INTEGRATION_DISCARD_DISKS:-0} == 1 ]]; }; then
          rm -f "$RUN_DIR"/*.qcow2
        fi
        printf "%d %d\n" "$FAILURES" "$KNOWN_FAILURES" >"$RUN_DIR/.counts"
        exit "$rc"
      ' EXIT
      "$fn"
    ) >"$wlog" 2>&1 &
    pid=$!
    names+=("$name")
    pids+=("$pid")
    WAVE_PIDS+=("$pid")
  done

  for i in "${!pids[@]}"; do
    rc=0
    wait "${pids[i]}" || rc=$?
    name="${names[i]}"
    cat "$SB_RUN_DIR/$name.log"
    f=0 kf=0
    if [[ -f $SB_RUN_DIR/$name/.counts ]]; then
      read -r f kf <"$SB_RUN_DIR/$name/.counts" || true
      rm -f "$SB_RUN_DIR/$name/.counts"
    fi
    FAILURES=$((FAILURES + f))
    KNOWN_FAILURES=$((KNOWN_FAILURES + kf))
    if ((rc != 0)); then
      printf 'not ok - %s exited with status %d\n' "$name" "$rc"
      FAILURES=$((FAILURES + 1))
    fi
  done
  WAVE_PIDS=()
}

# ---------------------------------------------------------------------------
# Prep: overlay with omarchy-boot-secure and signed kernel ready
# ---------------------------------------------------------------------------
PREP_DISK="$SB_RUN_DIR/sb-prep.qcow2"
PREP_VARS="$SB_RUN_DIR/sb-prep-vars.fd"
qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$PREP_DISK" >/dev/null
cp "$FRESH_VARS" "$PREP_VARS"

log "Prep: installing omarchy-boot-secure on UEFI systemd-boot base"
boot_sb "$PREP_DISK" "$PREP_VARS" secboot prep
backend=$(installed_boot_loader)
if [[ $backend != "systemd-boot" && ${EXPECTED_LOADER:-} != "systemd-boot" ]]; then
  log "secure-boot skipped: base install uses $backend (not systemd-boot)"
  finish
  exit 0
fi
check "base uses systemd-boot (got: $backend)" test "$backend" = "systemd-boot"

for attempt in 1 2 3; do
  ssh_sudo "OMARCHY_ALLOW_DIRECT_PACMAN=1 pacman -Sy --noconfirm --needed omarchy-boot-secure sbctl sbsigntools systemd-boot-omarchy-signed" && break
  [[ $attempt -lt 3 ]] || { echo "pacman failed after 3 attempts" >&2; exit 1; }
  sleep 10
done
if ! ssh_sudo "sbverify --cert /usr/share/omarchy/default/boot/omarchy-secure-boot-ca.pem /usr/lib/modules/\$(uname -r)/vmlinuz >/dev/null 2>&1"; then
  log "Installing signed linux-omarchy kernel"
  ssh_sudo "OMARCHY_ALLOW_DIRECT_PACMAN=1 pacman -S --noconfirm linux-omarchy && omarchy-boot-rebuild && sync"
  boot_sb "$PREP_DISK" "$PREP_VARS" secboot prep-signed
fi
ssh_sudo "sync"
stop_sb_vm

# ---------------------------------------------------------------------------
# SB-1: Setup Mode -> enforcing Secure Boot (14/14 status) + idempotency
# ---------------------------------------------------------------------------
run_sb1() {
  local sm sb
  log "SB-1: Setup Mode -> enforcing Secure Boot"
  clone_prep sb1 "$SB_RUN_DIR"
  boot_sb "$SB_RUN_DIR/sb1.qcow2" "$SB_RUN_DIR/sb1-vars.fd" secboot sb1-setup

  sm=$(efivar_byte "SetupMode-8be4df61-93ca-11d2-aa0d-00e098032b8c")
  sb=$(efivar_byte "SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c")
  check "SB-1: starts in Setup Mode (SetupMode=$sm, SecureBoot=$sb)" test "$sm" = "1" -a "$sb" = "0"
  check "SB-1: omarchy-boot-secure --check passes" ssh_sudo "omarchy-boot-secure --check"
  check "SB-1: enable --yes succeeds in Setup Mode" ssh_sudo "omarchy-boot-secure enable --yes"
  check "SB-1: same-boot disable --yes refuses due to pending reboot" \
    ssh_sudo "! omarchy-boot-secure disable --yes >/dev/null 2>&1"
  ssh_sudo "sync"

  boot_sb "$SB_RUN_DIR/sb1.qcow2" "$SB_RUN_DIR/sb1-vars.fd" secboot sb1-enforcing
  check_sb_status "SB-1: omarchy-boot-secure status passes all 14 checks"
  check "SB-1: omarchy-boot-sync verify exits 0" ssh_sudo "omarchy-boot-sync verify >/dev/null"
  check "SB-1: re-running enable is idempotent" \
    ssh_sudo "out=\$(omarchy-boot-secure enable) && grep -qi \"already enabled\" <<<\"\$out\""

  ssh_sudo "sync"
  stop_sb_vm
  cp "$SB_RUN_DIR/sb1-vars.fd" "$SB_RUN_DIR/sb1-enforcing-vars.fd"
}

# ---------------------------------------------------------------------------
# SB-2: User Mode with existing sbctl keys (--custom --append --partial db)
# ---------------------------------------------------------------------------
run_sb2() {
  local sm2
  log "SB-2: User Mode existing sbctl keys append path"
  clone_prep sb2
  boot_sb "$RUN_DIR/sb2.qcow2" "$RUN_DIR/sb2-vars.fd" secboot sb2-setup
  ssh_sudo "sbctl create-keys && sbctl enroll-keys --microsoft --ignore-immutable"
  sm2=$(efivar_byte "SetupMode-8be4df61-93ca-11d2-aa0d-00e098032b8c")
  check "SB-2: SetupMode=0 without Omarchy CA in db" test "$sm2" = "0"
  check "SB-2: User Mode with missing sbctl keys refuses" \
    ssh_sudo "bash -ec '
      mv /var/lib/sbctl/keys /var/lib/sbctl/keys.bak
      trap \"mv /var/lib/sbctl/keys.bak /var/lib/sbctl/keys\" EXIT
      ! omarchy-boot-secure enable --yes >/dev/null 2>&1
    '"
  check "SB-2: enable --yes appends Omarchy CA in User Mode" \
    ssh_sudo "omarchy-boot-secure enable --yes >/tmp/sb2.out 2>&1 && grep -qi \"appending Omarchy Root CA\" /tmp/sb2.out"
  ssh_sudo "sync"
  boot_sb "$RUN_DIR/sb2.qcow2" "$RUN_DIR/sb2-vars.fd" secboot sb2-enforcing
  check "SB-2: status 14/14 PASS after User Mode append" ssh_sudo "omarchy-boot-secure status >/dev/null"
  stop_sb_vm
}

# ---------------------------------------------------------------------------
# SB-5: Windows Boot Manager on ESP preserves EFI/BOOT/BOOTX64.EFI
# ---------------------------------------------------------------------------
run_sb5() {
  local before_hash after_hash
  log "SB-5: Windows Boot Manager on ESP preserves BOOTX64.EFI"
  clone_prep sb5
  boot_sb "$RUN_DIR/sb5.qcow2" "$RUN_DIR/sb5-vars.fd" secboot sb5-setup
  ssh_sudo "read -r pk part < <(lsblk -nro PKNAME,PARTN \"\$(findmnt -no SOURCE /boot)\") && efibootmgr --create --disk \"/dev/\$pk\" --part \"\$part\" --label \"Omarchy Boot\" --loader \"\\\\EFI\\\\systemd\\\\systemd-bootx64.efi\" >/dev/null"
  ssh_sudo "mkdir -p /boot/EFI/Microsoft/Boot && printf \"fake-win-bootmgr\" >/boot/EFI/Microsoft/Boot/bootmgfw.efi && printf \"third-party-fallback\" >/boot/EFI/BOOT/BOOTX64.EFI && sync"
  before_hash=$(ssh_sudo "sha256sum /boot/EFI/BOOT/BOOTX64.EFI | awk '{print \$1}'" | tr -d "\r\n")
  check "SB-5: enable --yes succeeds beside Windows Boot Manager" ssh_sudo "omarchy-boot-secure enable --yes"
  after_hash=$(ssh_sudo "sha256sum /boot/EFI/BOOT/BOOTX64.EFI | awk '{print \$1}'" | tr -d "\r\n")
  check "SB-5: BOOTX64.EFI untouched beside Windows Boot Manager" test "$before_hash" = "$after_hash"
  ssh_sudo "sync"
  boot_sb "$RUN_DIR/sb5.qcow2" "$RUN_DIR/sb5-vars.fd" secboot sb5-enforcing
  check "SB-5: status 14/14 PASS beside Windows Boot Manager" ssh_sudo "omarchy-boot-secure status >/dev/null"
  stop_sb_vm
}

# ---------------------------------------------------------------------------
# SB-3 preflight: no-TPM and no-IOMMU refusals (independent of SB-1)
# ---------------------------------------------------------------------------
run_sb3_preflight() {
  clone_prep sb3-notpm
  boot_sb "$RUN_DIR/sb3-notpm.qcow2" "$RUN_DIR/sb3-notpm-vars.fd" notpm sb3-notpm
  check "SB-3: --check refuses without TPM 2.0" ssh_sudo "! omarchy-boot-secure --check >/dev/null 2>&1"
  stop_sb_vm

  clone_prep sb3-noiommu
  boot_sb "$RUN_DIR/sb3-noiommu.qcow2" "$RUN_DIR/sb3-noiommu-vars.fd" noiommu sb3-noiommu
  check "SB-3: --check refuses without IOMMU" ssh_sudo "! omarchy-boot-secure --check >/dev/null 2>&1"
  stop_sb_vm
}

# ---------------------------------------------------------------------------
# SB-4: Snapshots (create/boot/restore), unsigned refusal, factory-reset refusal
# ---------------------------------------------------------------------------
run_sb4() {
  local sb_snap sb_snap2 sb4_cmdline
  log "SB-4: snapshots and refusals under enforcing Secure Boot"
  qemu-img create -f qcow2 -b "$SB_RUN_DIR/sb1.qcow2" -F qcow2 "$RUN_DIR/sb4.qcow2" >/dev/null
  cp "$SB_RUN_DIR/sb1-enforcing-vars.fd" "$RUN_DIR/sb4-vars.fd"
  boot_sb "$RUN_DIR/sb4.qcow2" "$RUN_DIR/sb4-vars.fd" secboot sb4-start

  check "SB-4: factory-reset refuses while secure_boot=enabled" \
    ssh_sudo "out=\$(omarchy-system-factory-reset --yes 2>&1) && exit 1; grep -qi \"Secure Boot is enabled\" <<<\"\$out\""
  check "SB-4: omarchy-snapshot create succeeds under Secure Boot" \
    ssh_sudo "OMARCHY_PATH=/usr/share/omarchy omarchy-snapshot create"
  sb_snap=$(ssh_guest "omarchy-snapshot list | head -1 | awk '{print \$1}'" | tr -d "\r\n")
  check "SB-4: snapshot number is numeric (got: $sb_snap)" grep -qxE "^[0-9]+$" <<<"$sb_snap"
  check "SB-4: snapshot Type 1 entry carries noresume" \
    ssh_sudo "grep -q noresume /boot/loader/entries/*snapshot-$sb_snap.conf"

  ssh_sudo "echo sb-after-snap > /etc/omarchy-sb-snap-marker && sync"
  check "SB-4: omarchy-snapshot boot arms snapshot #$sb_snap" \
    ssh_sudo "OMARCHY_PATH=/usr/share/omarchy omarchy-snapshot boot $sb_snap </dev/null"
  ssh_sudo "sync"
  boot_sb "$RUN_DIR/sb4.qcow2" "$RUN_DIR/sb4-vars.fd" secboot sb4-snap-boot
  check "SB-4: booted into snapshot #$sb_snap under enforcing Secure Boot" \
    ssh_guest "grep -q \"snapshots/$sb_snap/snapshot\" /proc/cmdline"
  check "SB-4: lockdown=integrity active in snapshot" \
    ssh_guest "grep -q \"\\[integrity\\]\" /sys/kernel/security/lockdown"
  check "SB-4: marker absent inside snapshot" ssh_guest "test ! -e /etc/omarchy-sb-snap-marker"

  check "SB-4: restore-stage passes all 5 SB invariants" ssh_sudo "omarchy-boot-sync restore-stage $sb_snap"
  ssh_sudo "sync"
  boot_sb "$RUN_DIR/sb4.qcow2" "$RUN_DIR/sb4-vars.fd" secboot sb4-restored
  sb4_cmdline=$(ssh_guest "cat /proc/cmdline")
  check "SB-4: restored boot runs live root, not .snapshots"   bash -c '! grep -Fq "/.snapshots/" <<<"$1"' _ "$sb4_cmdline"
  check "SB-4: restore journal committed after restore"   ssh_sudo "test ! -f /var/lib/omarchy/boot/restore/journal"
  check "SB-4: marker removed after SB snapshot restore" ssh_guest "test ! -e /etc/omarchy-sb-snap-marker"
  check "SB-4: status still 14/14 after restore" ssh_sudo "omarchy-boot-secure status >/dev/null"

  ssh_sudo "OMARCHY_PATH=/usr/share/omarchy omarchy-snapshot create"
  sb_snap2=$(ssh_guest "omarchy-snapshot list | head -1 | awk '{print \$1}'" | tr -d "\r\n")
  check "SB-4: restore-stage refuses snapshot with unsigned vmlinuz" \
    ssh_sudo "bash -ec '
      pin=\"/.snapshots/$sb_snap2/omarchy-boot-image\"
      test -s \"\$pin\"
      img=\"/var/lib/omarchy/boot/images/\$(cat \"\$pin\")/vmlinuz\"
      test -f \"\$img\"
      sbattach --remove \"\$img\"
      if out=\$(omarchy-boot-sync restore-stage $sb_snap2 2>&1); then
        exit 1
      fi
      grep -qi \"unsigned kernel\" <<<\"\$out\"
    '"
  stop_sb_vm
}

# ---------------------------------------------------------------------------
# SB-3: OVMF rejection, sbctl tracking/cleanup, custom hook & enforcing refusals
# ---------------------------------------------------------------------------
run_sb3_enforcing() {
  local tamper_rejected=0 tamper_booted=0 i screen
  log "SB-3: firmware rejection, sbctl tracking cleanup, and preflight refusals"
  qemu-img create -f qcow2 -b "$SB_RUN_DIR/sb1.qcow2" -F qcow2 "$RUN_DIR/sb3.qcow2" >/dev/null
  cp "$SB_RUN_DIR/sb1-enforcing-vars.fd" "$RUN_DIR/sb3-vars.fd"
  boot_sb "$RUN_DIR/sb3.qcow2" "$RUN_DIR/sb3-vars.fd" secboot sb3-start

  check "SB-3: disable --yes refuses while SecureBoot=1" \
    ssh_sudo "! omarchy-boot-secure disable --yes >/dev/null 2>&1"
  ssh_sudo "sbctl sign -s /boot/EFI/systemd/systemd-bootx64.efi"
  check "SB-3: sbctl-signed ESP loader fails status" ssh_sudo "! omarchy-boot-secure status >/dev/null 2>&1"
  check "SB-3: enable --yes untracks sbctl loader and restores 14/14 status" \
    ssh_sudo "omarchy-boot-secure enable --yes >/dev/null && omarchy-boot-secure status >/dev/null"

  check "SB-3: custom /etc/initcpio/post/sbctl causes enable --yes to refuse" \
    ssh_sudo "bash -ec '
      cp /etc/initcpio/post/sbctl /tmp/sbctl-guard.bak
      trap \"mv -f /tmp/sbctl-guard.bak /etc/initcpio/post/sbctl\" EXIT
      printf \"#!/bin/sh\\n# custom user hook\\n\" >/etc/initcpio/post/sbctl
      chmod 755 /etc/initcpio/post/sbctl
      if omarchy-boot-secure enable --yes >/dev/null 2>&1; then
        exit 1
      fi
      grep -q \"custom user hook\" /etc/initcpio/post/sbctl
    '"

  check "SB-3: DKMS tree causes --check to refuse" \
    ssh_sudo "bash -ec '
      mkdir -p /var/lib/dkms/fake-mod/1.0
      trap \"rm -rf /var/lib/dkms/fake-mod\" EXIT
      ! omarchy-boot-secure --check >/dev/null 2>&1
    '"

  check "SB-3: pending restore journal causes --check to refuse" \
    ssh_sudo "bash -ec '
      mkdir -p /var/lib/omarchy/boot/restore
      echo STATE=pending >/var/lib/omarchy/boot/restore/journal
      trap \"rm -f /var/lib/omarchy/boot/restore/journal\" EXIT
      ! omarchy-boot-secure --check >/dev/null 2>&1
    '"

  log "SB-3: stripping signature from ESP vmlinuz to prove OVMF rejects unsigned kernel"
  check "SB-3: stripped Authenticode signature from ESP vmlinuz" \
    ssh_sudo "bash -ec '
      stripped=0
      for k in /boot/omarchy-*/*/vmlinuz; do
        [[ -f \$k ]] || continue
        sbattach --remove \"\$k\"
        stripped=\$((stripped + 1))
      done
      ((stripped > 0))
      sync
    '"
  start_sb_vm "$RUN_DIR/sb3.qcow2" "$RUN_DIR/sb3-vars.fd" secboot sb3-tampered
  for ((i = 0; i < 20; i++)); do
    if ! vm_running; then
      break
    fi
    screen=$(ocr_screen || true)
    if grep -qiE "access denied|security violation|failed to execute" <<<"$screen" \
      || grep -qiE "access denied|security violation|failed to execute" "$SERIAL_LOG"; then
      tamper_rejected=1
      break
    fi
    if ssh -i "$SSH_KEY" -p "$SSH_PORT" -o BatchMode=yes -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null -o ConnectTimeout=2 "$GUEST_USER@127.0.0.1" true 2>/dev/null; then
      tamper_booted=1
      break
    fi
    sleep 2
  done
  capture_console "sb3-tampered-kernel-rejected" || true
  check "SB-3: OVMF Secure Boot rejected unsigned ESP kernel (rejected=$tamper_rejected, booted=$tamper_booted)" \
    test "$tamper_rejected" -eq 1 -a "$tamper_booted" -eq 0
  stop_sb_vm
}

# ---------------------------------------------------------------------------
# SB-6a & SB-6b: Disable & teardown back to UKIs (normal + --force)
# ---------------------------------------------------------------------------
run_sb6a() {
  log "SB-6a: disable and teardown back to UKIs"
  qemu-img create -f qcow2 -b "$SB_RUN_DIR/sb1.qcow2" -F qcow2 "$RUN_DIR/sb6a.qcow2" >/dev/null
  cp "$FRESH_VARS" "$RUN_DIR/sb6a-vars.fd"
  boot_sb "$RUN_DIR/sb6a.qcow2" "$RUN_DIR/sb6a-vars.fd" secboot sb6a-off
  check "SB-6a: disable --yes succeeds with SecureBoot=0" ssh_sudo "omarchy-boot-secure disable --yes"
  check "SB-6a: state is secure_boot=off" ssh_sudo "grep -q \"^secure_boot=off$\" /var/lib/omarchy/boot/state"
  # omarchy-boot-secure >= 1.1.6 (with guard-sbctl) keeps the managed guard on
  # disable; no-arg invocation prints usage to stderr and exits 2.
  if ssh_guest '{ omarchy-boot-secure 2>&1 || true; } | grep -qw guard-sbctl'; then
    check "SB-6a: managed /etc/initcpio/post/sbctl guard preserved" \
      ssh_sudo "test -x /etc/initcpio/post/sbctl && grep -qxF '# omarchy-boot-secure managed sbctl post hook' /etc/initcpio/post/sbctl"
  else
    check "SB-6a: /etc/initcpio/post/sbctl guard removed" ssh_sudo "test ! -e /etc/initcpio/post/sbctl"
  fi
  check "SB-6a: UKI restored under /boot/EFI/Linux/" ssh_sudo "ls /boot/EFI/Linux/*.efi >/dev/null 2>&1"
  ssh_sudo "sync"
  boot_sb "$RUN_DIR/sb6a.qcow2" "$RUN_DIR/sb6a-vars.fd" secboot sb6a-uki-reboot
  check "SB-6a: rebooted cleanly into UKI mode without lockdown=integrity" \
    ssh_guest "! grep -q lockdown=integrity /proc/cmdline"
  stop_sb_vm
}

run_sb6b() {
  log "SB-6b: disable --yes --force while SecureBoot=1"
  qemu-img create -f qcow2 -b "$SB_RUN_DIR/sb1.qcow2" -F qcow2 "$RUN_DIR/sb6b.qcow2" >/dev/null
  cp "$SB_RUN_DIR/sb1-enforcing-vars.fd" "$RUN_DIR/sb6b-vars.fd"
  boot_sb "$RUN_DIR/sb6b.qcow2" "$RUN_DIR/sb6b-vars.fd" secboot sb6b-start
  check "SB-6b: disable --yes --force succeeds while SecureBoot=1" ssh_sudo "omarchy-boot-secure disable --yes --force"
  check "SB-6b: state is secure_boot=off after --force" ssh_sudo "grep -q \"^secure_boot=off$\" /var/lib/omarchy/boot/state"
  stop_sb_vm
}

# Wave 1: everything backed directly by Prep (SB-1 also produces the enforcing base for Wave 2).
run_sb_wave \
  "sb1:run_sb1" \
  "sb2:run_sb2" \
  "sb5:run_sb5" \
  "sb3-preflight:run_sb3_preflight"

# Wave 2: everything backed by SB-1's enforcing overlay.
if [[ -f $SB_RUN_DIR/sb1.qcow2 && -f $SB_RUN_DIR/sb1-enforcing-vars.fd ]]; then
  run_sb_wave \
    "sb4:run_sb4" \
    "sb3-enforcing:run_sb3_enforcing" \
    "sb6a:run_sb6a" \
    "sb6b:run_sb6b"
else
  printf 'not ok - SB-1 did not produce enforcing base for Wave 2\n'
  ((FAILURES += 1))
fi

finish
