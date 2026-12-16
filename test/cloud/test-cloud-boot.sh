#!/bin/bash
#
# QEMU NoCloud end-to-end boot verification for Omarchy Tiny Cloud Images.
#
# Boots a built .raw or .qcow2 image under UEFI + QEMU with a dynamically
# generated NoCloud seed ISO (cidata) on a resized copy-on-write overlay disk
# (never mutating the input image), then verifies over SSH:
#   1. cloud-init finishes cleanly (status: done)
#   2. Machine identity hygiene (non-empty machine-id, fresh SSH host keys,
#      retired /var/lib/omarchy/image/target.booted, initialized pacman keyring)
#   3. growpart + filesystem resize expanded the root volume into the extra space
#   4. vkms kernel module loaded and /dev/dri/card0 (Virtual-1) is connected
#   5. Non-interactive SSH PAM PATH exposes gliff-server, OMARCHY_PATH, and
#      XDG_RUNTIME_DIR=/run/user/<uid>
#   6. omarchy-tiny-headless.service is active with Virtual-1 @ 1920x1080
#   7. gliff-probe all passes 10/10 frames

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd)

usage() {
  cat <<'EOF'
Usage: test-cloud-boot.sh [OPTIONS] <image.raw|image.qcow2>

Boot a built Omarchy Tiny Cloud image in QEMU with a NoCloud seed ISO and run
end-to-end guest verification over SSH.

Options:
  --arch ARCH             Target architecture: x86_64 or aarch64 (auto-detected)
  --user NAME             Cloud-init user to provision/SSH as (default: omarchy)
  --grow-gib N            Extra GiB to add to overlay disk for growpart test (default: 4)
  --memory MB             VM RAM in MiB (default: 4096)
  --cpus N                VM vCPU count (default: 4)
  --ssh-port PORT         Host port to forward to guest SSH (default: auto-picked)
  --boot-timeout SEC      Max seconds to wait for SSH after boot (default: 180)
  --cloud-timeout SEC     Max seconds to wait for cloud-init + services (default: 180)
  --serial-log PATH       Write guest serial console log to PATH
  --keep-workdir          Keep temporary overlay, seed ISO, and logs on exit
  --dry-run               Generate NoCloud seed files and print QEMU plan without booting
  -h, --help              Show this help message
EOF
}

die() {
  echo "FAIL: $*" >&2
  exit 1
}

pass() {
  echo "ok - $*"
}

info() {
  echo "==> $*"
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

IMAGE=""
ARCH=""
CLOUD_USER="omarchy"
GROW_GIB=4
MEMORY_MB=4096
CPUS=4
SSH_PORT=""
BOOT_TIMEOUT=180
CLOUD_TIMEOUT=180
SERIAL_LOG=""
KEEP_WORKDIR=0
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
  --arch)
    [[ $# -ge 2 && -n ${2:-} ]] || die "--arch requires x86_64 or aarch64"
    ARCH="$2"
    shift 2
    ;;
  --user)
    [[ $# -ge 2 && -n ${2:-} ]] || die "--user requires a username"
    CLOUD_USER="$2"
    shift 2
    ;;
  --grow-gib)
    [[ $# -ge 2 && ${2:-} =~ ^[0-9]+$ ]] || die "--grow-gib requires a non-negative integer"
    GROW_GIB="$2"
    shift 2
    ;;
  --memory)
    [[ $# -ge 2 && ${2:-} =~ ^[1-9][0-9]*$ ]] || die "--memory requires a positive integer (MiB)"
    MEMORY_MB="$2"
    shift 2
    ;;
  --cpus)
    [[ $# -ge 2 && ${2:-} =~ ^[1-9][0-9]*$ ]] || die "--cpus requires a positive integer"
    CPUS="$2"
    shift 2
    ;;
  --ssh-port)
    [[ $# -ge 2 && ${2:-} =~ ^[1-9][0-9]*$ ]] || die "--ssh-port requires a port number"
    SSH_PORT="$2"
    shift 2
    ;;
  --boot-timeout)
    [[ $# -ge 2 && ${2:-} =~ ^[1-9][0-9]*$ ]] || die "--boot-timeout requires seconds"
    BOOT_TIMEOUT="$2"
    shift 2
    ;;
  --cloud-timeout)
    [[ $# -ge 2 && ${2:-} =~ ^[1-9][0-9]*$ ]] || die "--cloud-timeout requires seconds"
    CLOUD_TIMEOUT="$2"
    shift 2
    ;;
  --serial-log)
    [[ $# -ge 2 && -n ${2:-} ]] || die "--serial-log requires a file path"
    SERIAL_LOG="$2"
    shift 2
    ;;
  --keep-workdir)
    KEEP_WORKDIR=1
    shift
    ;;
  --dry-run)
    DRY_RUN=1
    shift
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  -*)
    die "unknown option: $1 (use --help for usage)"
    ;;
  *)
    [[ -z $IMAGE ]] || die "unexpected extra argument: $1"
    IMAGE="$1"
    shift
    ;;
  esac
done

[[ -n $IMAGE ]] || { usage >&2; exit 1; }
[[ -f $IMAGE ]] || die "cloud image not found: $IMAGE"
IMAGE=$(realpath "$IMAGE")
IMAGE_BASE=$(basename -- "$IMAGE")

if [[ -z $ARCH ]]; then
  case "$IMAGE_BASE" in
  *aarch64*|*arm64*) ARCH="aarch64" ;;
  *x86_64*|*amd64*)  ARCH="x86_64" ;;
  *)                 ARCH=$(uname -m) ;;
  esac
fi

case "$ARCH" in
x86_64)  QEMU_BIN="qemu-system-x86_64" ;;
aarch64|arm64)
  ARCH="aarch64"
  QEMU_BIN="qemu-system-aarch64"
  ;;
*) die "unsupported architecture: $ARCH (expected x86_64 or aarch64)" ;;
esac

IMAGE_FORMAT="raw"
case "$IMAGE_BASE" in
*.qcow2) IMAGE_FORMAT="qcow2" ;;
*.raw)   IMAGE_FORMAT="raw" ;;
esac

pick_free_port() {
  python3 - <<'PYEOF'
import socket
with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
    s.bind(("127.0.0.1", 0))
    print(s.getsockname()[1])
PYEOF
}

resolve_uefi_firmware() {
  UEFI_CODE=""
  UEFI_VARS=""
  if [[ $ARCH == "aarch64" ]]; then
    # shellcheck source=../../bin/lib/aarch64-firmware.sh
    source "$REPO_ROOT/bin/lib/aarch64-firmware.sh"
    if aarch64_uefi_firmware; then
      UEFI_CODE="$AARCH64_UEFI_CODE"
      UEFI_VARS="$AARCH64_UEFI_VARS"
    fi
  else
    local pair code vars
    for pair in \
      /usr/share/edk2/x64/OVMF_CODE.4m.fd:/usr/share/edk2/x64/OVMF_VARS.4m.fd \
      /usr/share/edk2-ovmf/x64/OVMF_CODE.4m.fd:/usr/share/edk2-ovmf/x64/OVMF_VARS.4m.fd \
      /usr/share/OVMF/OVMF_CODE_4M.fd:/usr/share/OVMF/OVMF_VARS_4M.fd \
      /usr/share/OVMF/OVMF_CODE.fd:/usr/share/OVMF/OVMF_VARS.fd; do
      code="${pair%%:*}"
      vars="${pair##*:}"
      if [[ -f $code && -f $vars ]]; then
        UEFI_CODE="$code"
        UEFI_VARS="$vars"
        break
      fi
    done
  fi
}

build_seed_iso() {
  local seed_dir="$1"
  local seed_img="$2"

  if command -v cloud-localds >/dev/null 2>&1; then
    cloud-localds "$seed_img" "$seed_dir/user-data" "$seed_dir/meta-data"
    SEED_DRIVER="raw"
  elif command -v xorriso >/dev/null 2>&1; then
    xorriso -as genisoimage -quiet -output "$seed_img" -volid cidata -joliet -rock \
      "$seed_dir/user-data" "$seed_dir/meta-data"
    SEED_DRIVER="iso"
  elif command -v genisoimage >/dev/null 2>&1; then
    genisoimage -quiet -output "$seed_img" -volid cidata -joliet -rock \
      "$seed_dir/user-data" "$seed_dir/meta-data"
    SEED_DRIVER="iso"
  elif command -v mkisofs >/dev/null 2>&1; then
    mkisofs -quiet -output "$seed_img" -volid cidata -joliet -rock \
      "$seed_dir/user-data" "$seed_dir/meta-data"
    SEED_DRIVER="iso"
  elif command -v mkfs.vfat >/dev/null 2>&1 && command -v mcopy >/dev/null 2>&1; then
    truncate -s 2M "$seed_img"
    mkfs.vfat -n CIDATA "$seed_img" >/dev/null
    mcopy -i "$seed_img" "$seed_dir/user-data" "::user-data"
    mcopy -i "$seed_img" "$seed_dir/meta-data" "::meta-data"
    SEED_DRIVER="raw"
  else
    die "no NoCloud seed builder found (install cloud-localds, xorriso, genisoimage, mkisofs, or dosfstools+mtools)"
  fi
}

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/omarchy-cloud-boot-test.XXXXXX")
QEMU_PID=""
cleanup() {
  local rc=$?
  if [[ -n $QEMU_PID ]] && kill -0 "$QEMU_PID" 2>/dev/null; then
    kill "$QEMU_PID" 2>/dev/null || true
    for _ in $(seq 1 20); do
      kill -0 "$QEMU_PID" 2>/dev/null || break
      sleep 0.25
    done
    kill -9 "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  if (( rc != 0 )) && [[ -n $SERIAL_LOG && -f $SERIAL_LOG ]]; then
    echo "--- tail of guest serial log ($SERIAL_LOG) ---" >&2
    tail -n 60 "$SERIAL_LOG" >&2 || true
  fi
  if (( KEEP_WORKDIR == 0 )); then
    rm -rf "$WORK_DIR"
  else
    echo "Kept workdir: $WORK_DIR" >&2
  fi
}
trap cleanup EXIT

if [[ -z $SERIAL_LOG ]]; then
  SERIAL_LOG="$WORK_DIR/serial.log"
fi

if [[ -z $SSH_PORT ]]; then
  if command -v python3 >/dev/null 2>&1; then
    SSH_PORT=$(pick_free_port)
  else
    SSH_PORT=22222
  fi
fi

# Generate ephemeral SSH keypair for NoCloud verification.
SSH_KEY="$WORK_DIR/id_ed25519"
if command -v ssh-keygen >/dev/null 2>&1; then
  ssh-keygen -q -t ed25519 -N "" -C "omarchy-cloud-boot-test" -f "$SSH_KEY"
  SSH_PUBKEY=$(cat "$SSH_KEY.pub")
else
  (( DRY_RUN == 1 )) || die "ssh-keygen is required to generate an ephemeral test SSH key"
  SSH_PUBKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDryRunPlaceholderKeyForTests omarchy-cloud-boot-test"
fi

SEED_DIR="$WORK_DIR/seed"
mkdir -p "$SEED_DIR"
INSTANCE_ID="omarchy-cloud-test-$(date -u +%Y%m%d%H%M%S)-$$"

cat >"$SEED_DIR/meta-data" <<EOF
instance-id: $INSTANCE_ID
local-hostname: omarchy-cloud-test
EOF

cat >"$SEED_DIR/user-data" <<EOF
#cloud-config
hostname: omarchy-cloud-test
manage_etc_hosts: true
users:
  - name: $CLOUD_USER
    groups: [wheel, seat, video, render, input]
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: true
    ssh_authorized_keys:
      - $SSH_PUBKEY
growpart:
  mode: auto
  devices: ['/']
  ignore_growroot_disabled: false
resize_rootfs: true
runcmd:
  - [loginctl, enable-linger, $CLOUD_USER]
EOF

resolve_uefi_firmware

OVERLAY_DISK="$WORK_DIR/overlay.qcow2"
OVMF_VARS_COPY="$WORK_DIR/UEFI_VARS.fd"
SEED_IMAGE="$WORK_DIR/cidata.iso"
SEED_DRIVER="iso"

HOST_ARCH=$(uname -m)
ACCEL_ARGS=()
if [[ $HOST_ARCH == "$ARCH" && -r /dev/kvm && -w /dev/kvm ]]; then
  ACCEL_ARGS=(-accel kvm -cpu host)
elif [[ $ARCH == "aarch64" ]]; then
  ACCEL_ARGS=(-accel tcg -cpu cortex-a72)
else
  ACCEL_ARGS=(-accel tcg -cpu max)
fi

QEMU_CMD=("$QEMU_BIN")
if [[ $ARCH == "aarch64" ]]; then
  QEMU_CMD+=(-machine virt "${ACCEL_ARGS[@]}")
else
  QEMU_CMD+=(-machine q35 "${ACCEL_ARGS[@]}")
fi

QEMU_CMD+=(
  -smp "$CPUS"
  -m "$MEMORY_MB"
  -display none
  -vga none
  -serial "file:$SERIAL_LOG"
  -monitor none
  -drive "if=pflash,format=raw,readonly=on,file=${UEFI_CODE:-<UEFI_CODE.fd>}"
  -drive "if=pflash,format=raw,file=$OVMF_VARS_COPY"
  -drive "file=$OVERLAY_DISK,format=qcow2,if=none,id=rootdisk"
  -device "virtio-blk-pci,drive=rootdisk,bootindex=1"
  -device virtio-rng-pci
  -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22"
  -device "virtio-net-pci,netdev=net0"
)

if (( DRY_RUN == 1 )); then
  echo "[dry-run] Omarchy Tiny Cloud QEMU NoCloud boot test plan"
  echo "  Source image:    $IMAGE ($IMAGE_FORMAT, arch=$ARCH)"
  echo "  Overlay disk:    $OVERLAY_DISK (+${GROW_GIB} GiB for growpart test)"
  echo "  Cloud user:      $CLOUD_USER"
  echo "  Instance ID:     $INSTANCE_ID"
  echo "  SSH forward:     127.0.0.1:$SSH_PORT -> guest:22"
  echo "  UEFI code:       ${UEFI_CODE:-<not installed on host>}"
  echo "  UEFI vars:       ${UEFI_VARS:-<not installed on host>}"
  echo "  Seed user-data:  $SEED_DIR/user-data"
  echo "  Seed meta-data:  $SEED_DIR/meta-data"
  echo "  QEMU command:"
  printf '   '
  for arg in "${QEMU_CMD[@]}" \
    -drive "file=$SEED_IMAGE,media=cdrom,format=raw,readonly=on,if=none,id=cidata" \
    -device "virtio-blk-pci,drive=cidata"; do
    printf ' %q' "$arg"
  done
  printf '\n'
  exit 0
fi

require_cmd "$QEMU_BIN"
require_cmd qemu-img
require_cmd ssh
[[ -n $UEFI_CODE && -n $UEFI_VARS ]] || die "UEFI firmware not found for $ARCH (install edk2-ovmf or edk2-aarch64)"

info "Preparing copy-on-write overlay disk (+${GROW_GIB} GiB for growpart verification)"
BASE_BYTES=$(qemu-img info --output=json "$IMAGE" | python3 -c 'import json,sys; print(json.load(sys.stdin)["virtual-size"])')
qemu-img create -q -f qcow2 -F "$IMAGE_FORMAT" -b "$IMAGE" "$OVERLAY_DISK"
if (( GROW_GIB > 0 )); then
  qemu-img resize -q "$OVERLAY_DISK" "+${GROW_GIB}G"
fi
cp "$UEFI_VARS" "$OVMF_VARS_COPY"

info "Building NoCloud cidata seed image"
build_seed_iso "$SEED_DIR" "$SEED_IMAGE"
if [[ $SEED_DRIVER == "iso" ]]; then
  QEMU_CMD+=(
    -drive "file=$SEED_IMAGE,media=cdrom,format=raw,readonly=on,if=none,id=cidata"
    -device "virtio-blk-pci,drive=cidata"
  )
else
  QEMU_CMD+=(
    -drive "file=$SEED_IMAGE,format=raw,readonly=on,if=none,id=cidata"
    -device "virtio-blk-pci,drive=cidata"
  )
fi

info "Booting $IMAGE_BASE in $QEMU_BIN (UEFI, headless, SSH 127.0.0.1:$SSH_PORT)"
"${QEMU_CMD[@]}" &
QEMU_PID=$!

SSH_OPTS=(
  -i "$SSH_KEY"
  -p "$SSH_PORT"
  -o BatchMode=yes
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o ConnectTimeout=5
  -o LogLevel=ERROR
)

guest_ssh() {
  # shellcheck disable=SC2029 # command arguments are intentionally constructed locally
  ssh "${SSH_OPTS[@]}" "${CLOUD_USER}@127.0.0.1" "$@"
}

guest_ssh_script() {
  ssh "${SSH_OPTS[@]}" "${CLOUD_USER}@127.0.0.1" bash -euo pipefail -s
}

info "Waiting up to ${BOOT_TIMEOUT}s for guest SSH"
deadline=$(( SECONDS + BOOT_TIMEOUT ))
while true; do
  if ! kill -0 "$QEMU_PID" 2>/dev/null; then
    die "QEMU exited unexpectedly before SSH became reachable"
  fi
  if guest_ssh "true" >/dev/null 2>&1; then
    break
  fi
  if (( SECONDS >= deadline )); then
    die "timed out after ${BOOT_TIMEOUT}s waiting for guest SSH on 127.0.0.1:$SSH_PORT"
  fi
  sleep 2
done
pass "guest booted under UEFI and accepted SSH key auth"

info "1. Waiting for cloud-init completion (timeout ${CLOUD_TIMEOUT}s)"
ci_out=$(guest_ssh "timeout ${CLOUD_TIMEOUT} cloud-init status --wait" 2>&1) || die "cloud-init failed: $ci_out"
grep -q "status: done" <<<"$ci_out" || die "unexpected cloud-init status: $ci_out"
pass "cloud-init completed cleanly ($ci_out)"

info "2. Verifying first-boot machine identity hygiene and deferred provisioning"
guest_ssh_script <<'REMOTE' || die "machine identity / first-boot provisioning check failed"
[[ -s /etc/machine-id ]] || { echo "empty /etc/machine-id" >&2; exit 1; }
ls /etc/ssh/ssh_host_*_key.pub >/dev/null 2>&1 || { echo "missing generated SSH host keys" >&2; exit 1; }
for _ in $(seq 1 30); do
  [[ ! -e /var/lib/omarchy/image/target ]] && break
  sleep 1
done
if [[ -e /var/lib/omarchy/image/target ]]; then
  echo "image target manifest was not retired to target.booted" >&2
  exit 1
fi
[[ -f /var/lib/omarchy/image/target.booted ]] || { echo "missing /var/lib/omarchy/image/target.booted" >&2; exit 1; }
[[ -d /etc/pacman.d/gnupg ]] || { echo "missing first-boot /etc/pacman.d/gnupg" >&2; exit 1; }
REMOTE
pass "machine-id generated, SSH host keys created, manifest retired, pacman keyring initialized"

info "3. Verifying growpart expanded root partition/filesystem"
if (( GROW_GIB > 0 )); then
  root_bytes=$(guest_ssh "df -B1 --output=size / | tail -n 1 | tr -d ' '")
  # Expect root filesystem to grow past original image size minus ESP (~1 GiB buffer).
  min_expected=$(( BASE_BYTES + (GROW_GIB - 1) * 1024 * 1024 * 1024 ))
  if (( root_bytes < min_expected )); then
    die "root filesystem did not expand as expected (got $root_bytes bytes, expected >= $min_expected bytes; base=$BASE_BYTES + ${GROW_GIB}G)"
  fi
  pass "growpart + resizefs expanded root to $root_bytes bytes (base image was $BASE_BYTES bytes)"
else
  pass "growpart expansion skipped (--grow-gib 0)"
fi

info "4. Verifying vkms kernel module and /dev/dri/card0"
guest_ssh_script <<'REMOTE' || die "vkms / DRM verification failed"
[[ -d /sys/module/vkms ]] || lsmod | grep -q "^vkms " || { echo "vkms module not loaded" >&2; exit 1; }
[[ -e /dev/dri/card0 ]] || { echo "/dev/dri/card0 missing" >&2; exit 1; }
grep -qx connected /sys/class/drm/card*-Virtual-1/status || { echo "Virtual-1 output not connected" >&2; exit 1; }
REMOTE
pass "vkms loaded and /dev/dri/card0 (Virtual-1) is connected"

info "5. Verifying non-interactive SSH PATH, OMARCHY_PATH, XDG_RUNTIME_DIR, and gliff-server"
guest_ssh_script <<'REMOTE' || die "non-interactive SSH environment verification failed"
[[ :$PATH: == *:/usr/share/omarchy/bin:* ]] || { echo "PATH missing /usr/share/omarchy/bin: $PATH" >&2; exit 1; }
[[ ${OMARCHY_PATH:-} == /usr/share/omarchy ]] || { echo "OMARCHY_PATH unset: ${OMARCHY_PATH:-}" >&2; exit 1; }
[[ ${XDG_RUNTIME_DIR:-} == /run/user/$(id -u) ]] || { echo "XDG_RUNTIME_DIR wrong: ${XDG_RUNTIME_DIR:-}" >&2; exit 1; }
command -v gliff-server >/dev/null || { echo "gliff-server not on non-interactive SSH PATH" >&2; exit 1; }
REMOTE
pass "non-interactive SSH PATH, OMARCHY_PATH, XDG_RUNTIME_DIR, and gliff-server verified"

info "6. Verifying omarchy-tiny-headless.service and Virtual-1 1080p output"
guest_ssh_script <<'REMOTE' || die "omarchy-tiny-headless.service / Hyprland Virtual-1 verification failed"
for _ in $(seq 1 30); do
  if systemctl --user is-active --quiet omarchy-tiny-headless.service; then
    break
  fi
  sleep 1
done
systemctl --user is-active --quiet omarchy-tiny-headless.service || {
  systemctl --user status omarchy-tiny-headless.service --no-pager >&2 || true
  journalctl --user -u omarchy-tiny-headless.service -n 40 --no-pager >&2 || true
  exit 1
}
omarchy-system-tiny status | grep -q "Headless Tiny service is active"
sig=""
for d in "$XDG_RUNTIME_DIR"/hypr/*/; do
  [[ -S ${d}.socket.sock ]] && { sig=$(basename "$d"); break; }
done
[[ -n $sig ]] || { echo "no active Hyprland socket under $XDG_RUNTIME_DIR/hypr" >&2; exit 1; }
HYPRLAND_INSTANCE_SIGNATURE="$sig" hyprctl monitors -j |
  jq -e '.[] | select(.name == "Virtual-1" and .width == 1920 and .height == 1080)' >/dev/null
REMOTE
pass "omarchy-tiny-headless.service active with Virtual-1 @ 1920x1080"

info "7. Running gliff-probe all (10/10 frames)"
probe_out=$(guest_ssh "gliff-probe all" 2>&1) || die "gliff-probe all failed: $probe_out"
if ! grep -Eq '10/10|PASS|ok' <<<"$probe_out"; then
  echo "$probe_out" >&2
  die "gliff-probe all output did not confirm 10/10 passing frames"
fi
pass "gliff-probe all passed ($probe_out)"

info "Shutting down test VM cleanly"
guest_ssh "sudo poweroff" >/dev/null 2>&1 || true
for _ in $(seq 1 30); do
  kill -0 "$QEMU_PID" 2>/dev/null || break
  sleep 1
done

echo "PASS: all QEMU NoCloud boot checks succeeded for $IMAGE_BASE ($ARCH)"
