#!/bin/bash
# QEMU UEFI NoCloud end-to-end boot verification for Omarchy Cloud Images.
# Boots a non-destructive overlay disk with a generated NoCloud seed ISO and
# verifies cloud-init, hygiene, growpart, vkms, headless Hyprland + gliff-probe,
# reboot persistence, and ACPI poweroff over SSH.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd)

usage() {
  cat <<'EOF'
Usage: test-cloud-boot.sh [OPTIONS] <image.raw|image.qcow2>

Options:
  --arch x86_64|aarch64   Target architecture (auto-detected)
  --user NAME             Cloud-init user (default: omarchy, minimal seed)
  --storage TYPE          virtio (default), nvme, or scsi
  --vga none|virtio       Virtual VGA device (default: none)
  --test-package PKG      Optional package to install via cloud-init packages:
  --no-reboot             Skip second-boot reboot check
  --grow-gib N            Extra GiB to add to overlay for growpart (default: 4)
  --memory MB             VM RAM in MiB (default: 4096)
  --cpus N                VM vCPU count (default: 4)
  --ssh-port PORT         Host port forwarded to guest SSH (default: auto)
  --boot-timeout SEC      SSH wait timeout (default: 180)
  --cloud-timeout SEC     cloud-init wait timeout (default: 180)
  --serial-log PATH       Write guest serial console log to PATH
  --keep-workdir          Keep temporary overlay/seed/logs on exit
  --dry-run               Print resolved QEMU plan without booting
  -h, --help              Show this help message
EOF
}

die() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok - $*"; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"; }

IMAGE="" ARCH="" CLOUD_USER="omarchy" STORAGE="virtio" VGA_MODE="none" TEST_PACKAGE=""
DO_REBOOT=1 GROW_GIB=4 MEMORY_MB=4096 CPUS=4 SSH_PORT="" BOOT_TIMEOUT=180 CLOUD_TIMEOUT=180
SERIAL_LOG="" KEEP_WORKDIR=0 DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
  --arch) ARCH="${2:-}"; shift 2 ;;
  --user) CLOUD_USER="${2:-}"; shift 2 ;;
  --storage) STORAGE="${2:-}"; shift 2 ;;
  --vga) VGA_MODE="${2:-}"; shift 2 ;;
  --test-package) TEST_PACKAGE="${2:-}"; shift 2 ;;
  --no-reboot) DO_REBOOT=0; shift ;;
  --grow-gib) GROW_GIB="${2:-}"; shift 2 ;;
  --memory) MEMORY_MB="${2:-}"; shift 2 ;;
  --cpus) CPUS="${2:-}"; shift 2 ;;
  --ssh-port) SSH_PORT="${2:-}"; shift 2 ;;
  --boot-timeout) BOOT_TIMEOUT="${2:-}"; shift 2 ;;
  --cloud-timeout) CLOUD_TIMEOUT="${2:-}"; shift 2 ;;
  --serial-log) SERIAL_LOG="${2:-}"; shift 2 ;;
  --keep-workdir) KEEP_WORKDIR=1; shift ;;
  --dry-run) DRY_RUN=1; shift ;;
  -h|--help) usage; exit 0 ;;
  -*) die "unknown option: $1" ;;
  *) [[ -z $IMAGE ]] || die "unexpected extra argument: $1"; IMAGE="$1"; shift ;;
  esac
done

[[ -n $IMAGE && -f $IMAGE ]] || { usage >&2; exit 1; }
[[ $STORAGE =~ ^(virtio|nvme|scsi)$ ]] || die "invalid --storage: $STORAGE"
[[ $VGA_MODE =~ ^(none|virtio)$ ]] || die "invalid --vga: $VGA_MODE"
for opt_pair in "grow-gib:$GROW_GIB" "memory:$MEMORY_MB" "cpus:$CPUS" "boot-timeout:$BOOT_TIMEOUT" "cloud-timeout:$CLOUD_TIMEOUT"; do
  opt_name="${opt_pair%%:*}"; opt_val="${opt_pair#*:}"
  [[ $opt_val =~ ^[0-9]+$ ]] || die "invalid --$opt_name: $opt_val"
done
GROW_GIB=$((10#$GROW_GIB)); MEMORY_MB=$((10#$MEMORY_MB)); CPUS=$((10#$CPUS))
BOOT_TIMEOUT=$((10#$BOOT_TIMEOUT)); CLOUD_TIMEOUT=$((10#$CLOUD_TIMEOUT))
(( MEMORY_MB >= 512 && CPUS >= 1 && BOOT_TIMEOUT >= 10 && CLOUD_TIMEOUT >= 10 )) || die "numeric option out of valid range"
if [[ -n $SSH_PORT ]]; then
  [[ $SSH_PORT =~ ^[0-9]+$ ]] || die "invalid --ssh-port: $SSH_PORT"
  SSH_PORT=$((10#$SSH_PORT))
  (( SSH_PORT >= 1 && SSH_PORT <= 65535 )) || die "invalid --ssh-port: $SSH_PORT"
fi
IMAGE=$(realpath "$IMAGE")

if [[ -z $ARCH ]]; then
  [[ -f "$IMAGE.buildinfo" ]] && ARCH=$(awk -F= '$1 == "arch" { print $2; exit }' "$IMAGE.buildinfo")
  case "${ARCH:-${IMAGE##*/}}" in *aarch64*|*arm64*) ARCH="aarch64" ;; *) ARCH="x86_64" ;; esac
fi

if [[ -z $SSH_PORT ]]; then
  SSH_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()' 2>/dev/null || echo 22222)
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/omarchy-cloud-boot.XXXXXX")
QEMU_PID=""
cleanup() {
  if [[ -n $QEMU_PID ]] && kill -0 "$QEMU_PID" 2>/dev/null; then
    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  (( KEEP_WORKDIR == 0 )) && rm -rf "$WORK" || echo "Kept workdir: $WORK" >&2
}
trap cleanup EXIT

QMP_SOCK="$WORK/qmp.sock"
OVERLAY="$WORK/overlay.qcow2"
SEED_ISO="$WORK/cidata.iso"
SERIAL_OUT="${SERIAL_LOG:-$WORK/serial.log}"
IMG_FMT="raw"; [[ $IMAGE == *.qcow2 ]] && IMG_FMT="qcow2"

find_x86_firmware() {
  local f
  for f in /usr/share/edk2/x64/OVMF_CODE.4m.fd /usr/share/edk2/x64/OVMF_CODE.fd /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd; do
    [[ -f $f ]] && { printf '%s\n' "$f"; return 0; }
  done
  return 1
}

QEMU_BIN="qemu-system-${ARCH}"
QEMU_ARGS=(-name "omarchy-cloud-test" -m "$MEMORY_MB" -smp "$CPUS" -display none
  -serial "file:$SERIAL_OUT" -qmp "unix:$QMP_SOCK,server=on,wait=off"
  -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22"
  -device "virtio-net-pci,netdev=net0")

if [[ $ARCH == x86_64 ]]; then
  QEMU_ARGS+=(-machine "q35" -cpu "max")
  [[ -r /dev/kvm && -w /dev/kvm && $(uname -m) == x86_64 ]] && QEMU_ARGS+=(-accel kvm)
else
  QEMU_ARGS+=(-machine "virt" -cpu "max")
  [[ -r /dev/kvm && -w /dev/kvm && $(uname -m) == aarch64 ]] && QEMU_ARGS+=(-accel kvm)
fi
if [[ $VGA_MODE == virtio ]]; then
  if [[ $ARCH == aarch64 ]]; then
    QEMU_ARGS+=(-device "virtio-gpu-pci")
  else
    QEMU_ARGS+=(-device "virtio-vga")
  fi
else
  QEMU_ARGS+=(-vga none)
fi

case "$STORAGE" in
virtio) QEMU_ARGS+=(-drive "if=virtio,file=$OVERLAY,format=qcow2") ;;
nvme)   QEMU_ARGS+=(-drive "if=none,id=root0,file=$OVERLAY,format=qcow2" -device "nvme,drive=root0,serial=omarchy0") ;;
scsi)   QEMU_ARGS+=(-device "virtio-scsi-pci,id=scsi0" -drive "if=none,id=root0,file=$OVERLAY,format=qcow2" -device "scsi-hd,drive=root0,bus=scsi0.0") ;;
esac
QEMU_ARGS+=(-drive "if=virtio,file=$SEED_ISO,format=raw,readonly=on")

if (( DRY_RUN == 1 )); then
  cat <<EOF
[dry-run] QEMU boot verification plan:
  Image:        $IMAGE ($IMG_FMT, arch=$ARCH)
  User:         $CLOUD_USER ($([[ $CLOUD_USER == omarchy ]] && echo "minimal seed" || echo "custom user seed"))
  Storage bus:  $STORAGE  VGA: $VGA_MODE  QMP: $QMP_SOCK  SSH: 127.0.0.1:$SSH_PORT
  Command:      $QEMU_BIN ${QEMU_ARGS[*]}
EOF
  exit 0
fi

require_cmd "$QEMU_BIN"; require_cmd qemu-img; require_cmd ssh-keygen; require_cmd ssh; require_cmd jq
if [[ $ARCH == x86_64 ]]; then
  FW_CODE=$(find_x86_firmware) || die "UEFI firmware not found for $ARCH"
  QEMU_ARGS+=(-drive "if=pflash,format=raw,readonly=on,file=$FW_CODE")
else
  # shellcheck source=../../bin/lib/aarch64-firmware.sh
  source "$REPO_ROOT/bin/lib/aarch64-firmware.sh"
  aarch64_uefi_firmware || die "UEFI firmware pair not found for $ARCH"
  cp "$AARCH64_UEFI_VARS" "$WORK/efivars.fd"
  QEMU_ARGS+=(-drive "if=pflash,format=raw,readonly=on,file=$AARCH64_UEFI_CODE" -drive "if=pflash,format=raw,file=$WORK/efivars.fd")
fi

# Create resized copy-on-write overlay and NoCloud seed ISO.
BASE_BYTES=$(qemu-img info --output=json "$IMAGE" | jq -r '.["virtual-size"]')
qemu-img create -f qcow2 -F "$IMG_FMT" -b "$IMAGE" "$OVERLAY" >/dev/null
(( GROW_GIB > 0 )) && qemu-img resize "$OVERLAY" "+${GROW_GIB}G" >/dev/null

ssh-keygen -q -t ed25519 -N "" -f "$WORK/id_ed25519"
PUBKEY=$(<"$WORK/id_ed25519.pub")
mkdir -p "$WORK/seed"
printf 'instance-id: iid-test-%s\nlocal-hostname: omarchy-cloud-test\n' "$$" >"$WORK/seed/meta-data"
{
  printf '#cloud-config\n'
  if [[ $CLOUD_USER == omarchy ]]; then
    printf 'ssh_authorized_keys:\n  - %s\n' "$PUBKEY"
  else
    printf 'users:\n  - name: %s\n    groups: [wheel]\n    sudo: ALL=(ALL) NOPASSWD:ALL\n    shell: /bin/bash\n    ssh_authorized_keys:\n      - %s\n' "$CLOUD_USER" "$PUBKEY"
  fi
  [[ -n $TEST_PACKAGE ]] && printf 'packages:\n  - %s\n' "$TEST_PACKAGE"
} >"$WORK/seed/user-data"

if command -v cloud-localds >/dev/null 2>&1; then
  cloud-localds "$SEED_ISO" "$WORK/seed/user-data" "$WORK/seed/meta-data"
elif command -v xorriso >/dev/null 2>&1; then
  xorriso -as genisoimage -quiet -output "$SEED_ISO" -volid cidata -joliet -rock "$WORK/seed/user-data" "$WORK/seed/meta-data"
elif command -v bsdtar >/dev/null 2>&1; then
  bsdtar --format iso9660 --options 'iso9660:volume-id=cidata,iso9660:rockridge,iso9660:joliet' -cf "$SEED_ISO" -C "$WORK/seed" user-data meta-data
else
  die "cloud-localds, xorriso, or bsdtar required to build NoCloud seed ISO"
fi

"$QEMU_BIN" "${QEMU_ARGS[@]}" >/dev/null 2>&1 &
QEMU_PID=$!

SSH_OPTS=(-i "$WORK/id_ed25519" -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR)
# shellcheck disable=SC2029 # callers intentionally pass client-expanded arguments
guest_ssh() { ssh "${SSH_OPTS[@]}" "${CLOUD_USER}@127.0.0.1" "$@"; }

wait_ssh() {
  local deadline=$(( SECONDS + BOOT_TIMEOUT ))
  while ! guest_ssh true >/dev/null 2>&1; do
    kill -0 "$QEMU_PID" 2>/dev/null || die "QEMU exited unexpectedly (check $SERIAL_OUT)"
    (( SECONDS < deadline )) || die "timed out waiting for SSH on 127.0.0.1:$SSH_PORT"
    sleep 2
  done
}

wait_ssh
pass "booted under UEFI ($STORAGE) and accepted SSH as $CLOUD_USER"

ci_out=$(guest_ssh "timeout ${CLOUD_TIMEOUT} cloud-init status --wait" 2>&1) || die "cloud-init failed: $ci_out"
grep -q "status: done" <<<"$ci_out" || die "unexpected cloud-init status: $ci_out"
pass "cloud-init completed ($ci_out)"

guest_ssh bash -s "$CLOUD_USER" "$BASE_BYTES" "$GROW_GIB" "$TEST_PACKAGE" <<'REMOTE'
set -euo pipefail
cloud_user="$1" base_bytes="$2" grow_gib="$3" test_pkg="${4:-}"
[[ -s /etc/machine-id ]]
[[ -f /etc/ssh/ssh_host_ed25519_key.pub && -f /etc/ssh/ssh_host_rsa_key.pub && ! -e /etc/ssh/ssh_host_ecdsa_key ]]
for _ in $(seq 1 30); do [[ ! -e /var/lib/omarchy/image/pacman-keyring ]] && break; sleep 1; done
[[ -f /var/lib/omarchy/image/target.booted && ! -e /var/lib/omarchy/image/pacman-keyring ]]
sudo pacman-key --list-keys 40DFB630FF42BCFFB047046CF0134EE680CAC571 >/dev/null
for grp in seat video render; do [[ " $(id -nG) " == *" $grp "* ]]; done
[[ -f "/var/lib/systemd/linger/$cloud_user" ]]
sudo -n true
if [[ -n $test_pkg ]]; then pacman -Qi "$test_pkg" >/dev/null; fi
if (( grow_gib > 0 )); then
  root_bytes=$(df -B1 --output=size / | tail -n 1 | tr -d ' ')
  (( root_bytes >= base_bytes + (grow_gib - 1) * 1024 * 1024 * 1024 ))
fi
[[ -L /dev/dri/vkms && -c /dev/dri/vkms ]]
grep -qx connected /sys/class/drm/card*-Virtual-1/status
[[ :$PATH: == *:/usr/share/omarchy/bin:* && ${OMARCHY_PATH:-} == /usr/share/omarchy ]]
command -v gliff-server >/dev/null
[[ -s "$HOME/.local/state/omarchy/current/theme/foot.ini" && -s "$HOME/.local/share/keyrings/Default_keyring.keyring" ]]
REMOTE
pass "hygiene, keyring, groups, linger, growpart, vkms, PATH, foot.ini, and keyring verified"

verify_cloud() {
  guest_ssh bash -s <<'REMOTE'
set -euo pipefail
for _ in $(seq 1 30); do
  if systemctl --user is-active --quiet omarchy-cloud-headless.service; then
    for d in "$XDG_RUNTIME_DIR"/hypr/*/; do
      [[ -S ${d}.socket.sock ]] || continue
      sig=$(basename "$d")
      mons=$(HYPRLAND_INSTANCE_SIGNATURE="$sig" hyprctl monitors -j 2>/dev/null || true)
      if jq -e '.[] | select(.name == "Virtual-1" and .width == 1920 and .height == 1080)' <<<"$mons" >/dev/null 2>&1; then
        if jq -e '.[] | select(.name == "Unknown-1")' <<<"$mons" >/dev/null 2>&1; then
          echo "unexpected Unknown-1 monitor present" >&2
          exit 1
        fi
        if pgrep -u "$(id -u)" -x quickshell >/dev/null 2>&1; then
          echo "unexpected desktop quickshell running in Cloud headless session" >&2
          exit 1
        fi
        for sub in protocols outputs permissions; do
          out=$(gliff-probe "$sub" 2>&1)
          if grep -q '^FAIL ' <<<"$out"; then
            echo "gliff-probe $sub failed: $out" >&2
            exit 1
          fi
        done
        all_out=$(gliff-probe all 2>&1)
        grep -q '^PASS decoded 10/10 frames' <<<"$all_out"
        exit 0
      fi
    done
  fi
  sleep 1
done
echo "=== verify_cloud timed out — guest diagnostics ===" >&2
systemctl status seatd.service omarchy-cloud-setup.service --no-pager >&2 || true
journalctl -b -u seatd.service -u omarchy-cloud-setup.service -n 40 --no-pager >&2 || true
systemctl --user status omarchy-cloud-headless.service --no-pager >&2 || true
journalctl --user -b -u omarchy-cloud-headless.service -n 40 --no-pager >&2 || true
exit 1
REMOTE
}
verify_cloud
pass "omarchy-cloud-headless active on Virtual-1 (1920x1080, no Unknown-1) & gliff-probe 10/10 PASS"

if (( DO_REBOOT == 1 )); then
  mid1=$(guest_ssh cat /etc/machine-id)
  boot1=$(guest_ssh cat /proc/sys/kernel/random/boot_id)
  [[ -n $mid1 && -n $boot1 ]] || die "failed to read initial machine-id/boot_id"
  guest_ssh "sudo systemctl reboot" >/dev/null 2>&1 || true
  reboot_deadline=$(( SECONDS + BOOT_TIMEOUT ))
  boot2=""
  while true; do
    sleep 3
    kill -0 "$QEMU_PID" 2>/dev/null || die "QEMU exited unexpectedly during reboot (check $SERIAL_OUT)"
    cand=$(guest_ssh cat /proc/sys/kernel/random/boot_id 2>/dev/null || true)
    if [[ -n $cand && $cand != "$boot1" ]]; then
      boot2="$cand"
      break
    fi
    (( SECONDS < reboot_deadline )) || die "guest boot_id did not change after reboot"
  done
  mid2=$(guest_ssh cat /etc/machine-id)
  [[ -n $mid2 && $mid2 == "$mid1" ]] || die "machine-id changed across reboot ($mid1 -> ${mid2:-<empty>})"
  verify_cloud
  pass "reboot persistence verified (boot_id $boot1 -> $boot2, same machine-id & headless Cloud)"
fi

# Clean ACPI poweroff via QMP system_powerdown
python3 - "$QMP_SOCK" <<'PYEOF'
import socket, sys, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sys.argv[1])
s.recv(4096)
s.sendall(b'{"execute":"qmp_capabilities"}\n')
s.recv(4096)
s.sendall(b'{"execute":"system_powerdown"}\n')
s.recv(4096)
s.close()
PYEOF
for _ in $(seq 1 60); do kill -0 "$QEMU_PID" 2>/dev/null || break; sleep 1; done
kill -0 "$QEMU_PID" 2>/dev/null && die "guest did not power off on ACPI system_powerdown"
qemu_rc=0
wait "$QEMU_PID" || qemu_rc=$?
QEMU_PID=""
(( qemu_rc == 0 )) || die "QEMU exited with status $qemu_rc during ACPI shutdown"
pass "ACPI system_powerdown shut guest down cleanly"
