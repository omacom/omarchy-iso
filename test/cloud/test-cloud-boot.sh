#!/bin/bash
#
# QEMU NoCloud end-to-end boot verification for Omarchy Tiny Cloud Images.
#
# Boots a built .raw or .qcow2 image under UEFI + QEMU with a dynamically
# generated NoCloud seed ISO (cidata) on a resized copy-on-write overlay disk
# (never mutating the input image), then verifies over SSH:
#   1. cloud-init finishes cleanly (status: done) with a minimal seed (testing
#      the baked default user, groups, sudo, growpart, and automatic linger
#      without supplying those settings in user-data) or a custom user seed
#   2. Machine identity hygiene (non-empty machine-id, fresh ed25519/rsa SSH
#      host keys, retired /var/lib/omarchy/image/target.booted, removed
#      pacman-keyring marker, populated Arch + Omarchy pacman keyring)
#   3. growpart + filesystem resize expanded the root volume into the extra space
#   4. vkms kernel module loaded, /dev/dri/vkms symlink points to vkms, and
#      Virtual-1 is connected (even when --vga virtio is attached)
#   5. Non-interactive SSH PAM PATH exposes gliff-server, OMARCHY_PATH, and
#      XDG_RUNTIME_DIR=/run/user/<uid>; foot.ini and unlocked keyring present
#   6. omarchy-tiny-headless.service is active with Virtual-1 @ 1920x1080 and
#      no Unknown-1 output
#   7. gliff-probe all reports 10/10 passing frames with zero FAIL lines
#   8. Clean second-boot reboot persistence (unless --no-reboot)
#   9. Clean ACPI poweroff via QMP system_powerdown (verifying HandlePowerKey=poweroff)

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
  --user NAME             Cloud-init user to provision/SSH as (default: omarchy, minimal seed)
  --storage TYPE          Root disk controller: virtio (default), nvme, or scsi
  --vga MODE              Virtual VGA device: none (default) or virtio (tests vkms pinning)
  --test-package PKG      Optional package to install via cloud-init packages: (tests keyring ordering)
  --no-reboot             Skip second-boot reboot verification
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
STORAGE="virtio"
VGA_MODE="none"
TEST_PACKAGE=""
DO_REBOOT=1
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
  --storage)
    [[ $# -ge 2 && -n ${2:-} ]] || die "--storage requires virtio, nvme, or scsi"
    STORAGE="$2"
    shift 2
    ;;
  --vga)
    [[ $# -ge 2 && -n ${2:-} ]] || die "--vga requires none or virtio"
    VGA_MODE="$2"
    shift 2
    ;;
  --test-package)
    [[ $# -ge 2 && -n ${2:-} ]] || die "--test-package requires a package name"
    TEST_PACKAGE="$2"
    shift 2
    ;;
  --no-reboot)
    DO_REBOOT=0
    shift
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

case "$STORAGE" in
virtio|nvme|scsi) ;;
*) die "unsupported --storage: $STORAGE (expected virtio, nvme, or scsi)" ;;
esac

case "$VGA_MODE" in
none|virtio) ;;
*) die "unsupported --vga: $VGA_MODE (expected none or virtio)" ;;
esac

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

send_qmp_powerdown() {
  local sock="$1"
  python3 - "$sock" <<'PYEOF'
import json, socket, sys

sock_path = sys.argv[1]
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
    s.settimeout(10)
    s.connect(sock_path)
    # Read QMP greeting
    s.recv(4096)
    s.sendall(json.dumps({"execute": "qmp_capabilities"}).encode() + b"\n")
    s.recv(4096)
    s.sendall(json.dumps({"execute": "system_powerdown"}).encode() + b"\n")
    resp = s.recv(4096).decode("utf-8", errors="replace")
    if '"error"' in resp:
        raise SystemExit(f"QMP system_powerdown error: {resp}")
PYEOF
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

# Minimal seed by default: do NOT supply groups, sudo, growpart, resize_rootfs,
# or `loginctl enable-linger` so the test verifies the image's own baked defaults
# and omarchy-cloud-tiny-setup rather than supplying the behavior under test.
if [[ $CLOUD_USER == "omarchy" ]]; then
  cat >"$SEED_DIR/user-data" <<EOF
#cloud-config
ssh_authorized_keys:
  - $SSH_PUBKEY
EOF
else
  cat >"$SEED_DIR/user-data" <<EOF
#cloud-config
users:
  - name: $CLOUD_USER
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: true
    ssh_authorized_keys:
      - $SSH_PUBKEY
EOF
fi

if [[ -n $TEST_PACKAGE ]]; then
  cat >>"$SEED_DIR/user-data" <<EOF
packages:
  - $TEST_PACKAGE
EOF
fi

resolve_uefi_firmware

OVERLAY_DISK="$WORK_DIR/overlay.qcow2"
OVMF_VARS_COPY="$WORK_DIR/UEFI_VARS.fd"
SEED_IMAGE="$WORK_DIR/cidata.iso"
QMP_SOCK="$WORK_DIR/qmp.sock"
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
)
if [[ $VGA_MODE == "virtio" ]]; then
  QEMU_CMD+=(-vga none -device virtio-vga)
else
  QEMU_CMD+=(-vga none)
fi

QEMU_CMD+=(
  -serial "file:$SERIAL_LOG"
  -monitor none
  -qmp "unix:$QMP_SOCK,server=on,wait=off"
  -drive "if=pflash,format=raw,readonly=on,file=${UEFI_CODE:-<UEFI_CODE.fd>}"
  -drive "if=pflash,format=raw,file=$OVMF_VARS_COPY"
  -drive "file=$OVERLAY_DISK,format=qcow2,if=none,id=rootdisk"
)

case "$STORAGE" in
virtio)
  QEMU_CMD+=(-device "virtio-blk-pci,drive=rootdisk,bootindex=1")
  ;;
nvme)
  QEMU_CMD+=(-device "nvme,drive=rootdisk,serial=omarchy0,bootindex=1")
  ;;
scsi)
  QEMU_CMD+=(
    -device "virtio-scsi-pci,id=scsi0"
    -device "scsi-hd,bus=scsi0.0,drive=rootdisk,bootindex=1"
  )
  ;;
esac

QEMU_CMD+=(
  -device virtio-rng-pci
  -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22"
  -device "virtio-net-pci,netdev=net0"
)

if (( DRY_RUN == 1 )); then
  echo "[dry-run] Omarchy Tiny Cloud QEMU NoCloud boot test plan"
  echo "  Source image:    $IMAGE ($IMAGE_FORMAT, arch=$ARCH)"
  echo "  Overlay disk:    $OVERLAY_DISK (+${GROW_GIB} GiB for growpart test)"
  echo "  Storage bus:     $STORAGE"
  echo "  VGA mode:        $VGA_MODE"
  echo "  Cloud user:      $CLOUD_USER ($([[ $CLOUD_USER == omarchy ]] && echo "minimal seed" || echo "custom user seed"))"
  echo "  Reboot test:     $([[ $DO_REBOOT -eq 1 ]] && echo yes || echo no)"
  echo "  Instance ID:     $INSTANCE_ID"
  echo "  SSH forward:     127.0.0.1:$SSH_PORT -> guest:22"
  echo "  QMP socket:      $QMP_SOCK (ACPI system_powerdown)"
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
require_cmd python3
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

info "Booting $IMAGE_BASE in $QEMU_BIN (UEFI, storage=$STORAGE, vga=$VGA_MODE, SSH 127.0.0.1:$SSH_PORT)"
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

wait_for_ssh() {
  local label="$1"
  local deadline=$(( SECONDS + BOOT_TIMEOUT ))
  while true; do
    if ! kill -0 "$QEMU_PID" 2>/dev/null; then
      die "QEMU exited unexpectedly while waiting for $label"
    fi
    if guest_ssh "true" >/dev/null 2>&1; then
      return 0
    fi
    if (( SECONDS >= deadline )); then
      die "timed out after ${BOOT_TIMEOUT}s waiting for $label on 127.0.0.1:$SSH_PORT"
    fi
    sleep 2
  done
}

info "Waiting up to ${BOOT_TIMEOUT}s for guest SSH"
wait_for_ssh "first-boot SSH"
pass "guest booted under UEFI ($STORAGE) and accepted SSH key auth as $CLOUD_USER"

info "1. Waiting for cloud-init completion (timeout ${CLOUD_TIMEOUT}s)"
ci_out=$(guest_ssh "timeout ${CLOUD_TIMEOUT} cloud-init status --wait" 2>&1) || die "cloud-init failed: $ci_out"
grep -q "status: done" <<<"$ci_out" || die "unexpected cloud-init status: $ci_out"
pass "cloud-init completed cleanly ($ci_out)"

info "2. Verifying machine identity hygiene, account defaults, and deferred pacman keyring"
guest_ssh_script <<REMOTE || die "machine identity / first-boot provisioning check failed"
[[ -s /etc/machine-id ]] || { echo "empty /etc/machine-id" >&2; exit 1; }
[[ -f /etc/ssh/ssh_host_ed25519_key.pub && -f /etc/ssh/ssh_host_rsa_key.pub ]] || { echo "missing generated ed25519/rsa SSH host keys" >&2; exit 1; }
[[ ! -e /etc/ssh/ssh_host_ecdsa_key ]] || { echo "unexpected ECDSA SSH host key (sshdgenkeys not masked)" >&2; exit 1; }
for _ in \$(seq 1 30); do
  [[ ! -e /var/lib/omarchy/image/pacman-keyring && ! -e /var/lib/omarchy/image/target ]] && break
  sleep 1
done
[[ ! -e /var/lib/omarchy/image/target ]] || { echo "image target manifest was not retired to target.booted" >&2; exit 1; }
[[ -f /var/lib/omarchy/image/target.booted ]] || { echo "missing /var/lib/omarchy/image/target.booted" >&2; exit 1; }
[[ ! -e /var/lib/omarchy/image/pacman-keyring ]] || { echo "deferred pacman-keyring marker still present (keyring init failed or did not run)" >&2; exit 1; }
sudo pacman-key --list-keys 40DFB630FF42BCFFB047046CF0134EE680CAC571 >/dev/null || { echo "Omarchy key missing from pacman keyring" >&2; exit 1; }
# Verify groups, linger, and passwordless sudo
user_groups=" \$(id -nG) "
for grp in seat video render input; do
  [[ \$user_groups == *" \$grp "* ]] || { echo "user missing required DRM/seat group \$grp (\$user_groups)" >&2; exit 1; }
done
if [[ "${CLOUD_USER}" == "omarchy" ]]; then
  for grp in wheel docker; do
    [[ \$user_groups == *" \$grp "* ]] || { echo "default omarchy user missing baked group \$grp (\$user_groups)" >&2; exit 1; }
  done
fi
[[ -f "/var/lib/systemd/linger/${CLOUD_USER}" ]] || { echo "linger not enabled for ${CLOUD_USER}" >&2; exit 1; }
sudo -n true || { echo "passwordless sudo failed for ${CLOUD_USER}" >&2; exit 1; }
REMOTE
pass "machine-id generated, ed25519/rsa SSH keys created, keyring populated, groups & linger verified"

if [[ -n $TEST_PACKAGE ]]; then
  guest_ssh "pacman -Qi '$TEST_PACKAGE' >/dev/null" || die "cloud-init packages: failed to install $TEST_PACKAGE"
  pass "cloud-init packages: installed $TEST_PACKAGE cleanly after keyring init"
fi

FIRST_MACHINE_ID=$(guest_ssh "cat /etc/machine-id")

info "3. Verifying growpart expanded root partition/filesystem"
if (( GROW_GIB > 0 )); then
  root_bytes=$(guest_ssh "df -B1 --output=size / | tail -n 1 | tr -d ' '")
  min_expected=$(( BASE_BYTES + (GROW_GIB - 1) * 1024 * 1024 * 1024 ))
  if (( root_bytes < min_expected )); then
    die "root filesystem did not expand as expected (got $root_bytes bytes, expected >= $min_expected bytes; base=$BASE_BYTES + ${GROW_GIB}G)"
  fi
  pass "growpart + resizefs expanded root to $root_bytes bytes (base image was $BASE_BYTES bytes)"
else
  pass "growpart expansion skipped (--grow-gib 0)"
fi

info "4. Verifying vkms kernel module, /dev/dri/vkms symlink, and Virtual-1"
guest_ssh_script <<'REMOTE' || die "vkms / DRM verification failed"
[[ -d /sys/module/vkms ]] || lsmod | grep -q "^vkms " || { echo "vkms module not loaded" >&2; exit 1; }
[[ -L /dev/dri/vkms && -c /dev/dri/vkms ]] || { echo "/dev/dri/vkms symlink missing" >&2; exit 1; }
grep -qx connected /sys/class/drm/card*-Virtual-1/status || { echo "Virtual-1 output not connected" >&2; exit 1; }
REMOTE
pass "vkms loaded, /dev/dri/vkms symlink active, and Virtual-1 connected"

info "5. Verifying non-interactive SSH PATH, OMARCHY_PATH, XDG_RUNTIME_DIR, foot theme, and keyring"
guest_ssh_script <<'REMOTE' || die "non-interactive SSH environment / user seed verification failed"
[[ :$PATH: == *:/usr/share/omarchy/bin:* ]] || { echo "PATH missing /usr/share/omarchy/bin: $PATH" >&2; exit 1; }
[[ ${OMARCHY_PATH:-} == /usr/share/omarchy ]] || { echo "OMARCHY_PATH unset: ${OMARCHY_PATH:-}" >&2; exit 1; }
[[ ${XDG_RUNTIME_DIR:-} == /run/user/$(id -u) ]] || { echo "XDG_RUNTIME_DIR wrong: ${XDG_RUNTIME_DIR:-}" >&2; exit 1; }
command -v gliff-server >/dev/null || { echo "gliff-server not on non-interactive SSH PATH" >&2; exit 1; }
[[ -s "$HOME/.local/state/omarchy/current/theme/foot.ini" ]] || { echo "missing pre-seeded foot.ini" >&2; exit 1; }
[[ -s "$HOME/.local/share/keyrings/Default_keyring.keyring" ]] || { echo "missing unlocked default keyring" >&2; exit 1; }
REMOTE
pass "non-interactive SSH PATH, OMARCHY_PATH, XDG_RUNTIME_DIR, foot.ini, and unlocked keyring verified"

verify_headless_tiny() {
  guest_ssh_script <<'REMOTE'
ready=0
monitors_json=""
sig=""
for _ in $(seq 1 30); do
  if systemctl --user is-active --quiet omarchy-tiny-headless.service; then
    sig=""
    for d in "$XDG_RUNTIME_DIR"/hypr/*/; do
      [[ -S ${d}.socket.sock ]] && { sig=$(basename "$d"); break; }
    done
    if [[ -n $sig ]]; then
      monitors_json=$(HYPRLAND_INSTANCE_SIGNATURE="$sig" hyprctl monitors -j 2>/dev/null || true)
      if [[ -n $monitors_json ]] &&
         jq -e '.[] | select(.name == "Virtual-1" and .width == 1920 and .height == 1080)' <<<"$monitors_json" >/dev/null 2>&1; then
        ready=1
        break
      fi
    fi
  fi
  sleep 1
done

if (( ready == 0 )); then
  systemctl --user status omarchy-tiny-headless.service --no-pager >&2 || true
  journalctl --user -u omarchy-tiny-headless.service -n 40 --no-pager >&2 || true
  echo "Last hyprctl monitors -j (sig=${sig:-none}): ${monitors_json:-<empty>}" >&2
  exit 1
fi
[[ -e "$HOME/.local/state/omarchy/tiny" ]] || { echo "missing ~/.local/state/omarchy/tiny marker" >&2; exit 1; }
if jq -e '.[] | select(.name | startswith("Unknown-"))' <<<"$monitors_json" >/dev/null; then
  echo "Hyprland picked up an unexpected Unknown-* simpledrm output: $monitors_json" >&2
  exit 1
fi
REMOTE
}

info "6. Verifying omarchy-tiny-headless.service and Virtual-1 1080p output (vkms-pinned)"
verify_headless_tiny || die "omarchy-tiny-headless.service / Hyprland Virtual-1 verification failed"
pass "omarchy-tiny-headless.service active with Virtual-1 @ 1920x1080 (zero Unknown-* outputs)"

info "7. Running gliff-probe (compositor protocols/outputs/permissions + CPU 10/10 frame round-trip)"
for sub in protocols outputs permissions; do
  sub_out=$(guest_ssh "gliff-probe $sub" 2>&1) || die "gliff-probe $sub failed: $sub_out"
  if grep -Eq '^FAIL ' <<<"$sub_out"; then
    echo "$sub_out" >&2
    die "gliff-probe $sub reported a compositor failure"
  fi
done
probe_out=$(guest_ssh "gliff-probe all" 2>&1) || die "gliff-probe all failed: $probe_out"
# On software-rendered vkms cloud VMs, gliff-probe all may emit expected GPU/VA-API/Vulkan
# unavailability diagnostics before running the mandatory CPU round-trip. Require exit 0
# plus explicit 10/10 decoded frames and PSNR PASS lines.
if ! grep -qx 'PASS decoded 10/10 frames' <<<"$probe_out" ||
   ! grep -Eq '^PASS min RGB PSNR ' <<<"$probe_out"; then
  echo "$probe_out" >&2
  die "gliff-probe all did not confirm CPU decoded 10/10 frames and PSNR PASS"
fi
pass "gliff-probe passed (protocols, outputs, permissions + CPU decoded 10/10 frames)"

if (( DO_REBOOT == 1 )); then
  info "8. Rebooting guest and verifying second-boot persistence"
  first_boot_id=$(guest_ssh "cat /proc/sys/kernel/random/boot_id")
  guest_ssh "sudo reboot" >/dev/null 2>&1 || true
  sleep 3
  wait_for_ssh "second-boot SSH"
  second_boot_id=$(guest_ssh "cat /proc/sys/kernel/random/boot_id")
  [[ $second_boot_id != "$first_boot_id" ]] || die "guest boot_id did not change after reboot"
  second_machine_id=$(guest_ssh "cat /etc/machine-id")
  [[ $second_machine_id == "$FIRST_MACHINE_ID" ]] || die "/etc/machine-id changed across reboot"
  guest_ssh "[[ ! -e /etc/ssh/ssh_host_ecdsa_key ]]" || die "ECDSA host key appeared after reboot"
  verify_headless_tiny || die "omarchy-tiny-headless.service failed after reboot"
  pass "second boot succeeded with stable machine-id and active headless Tiny session"
fi

info "9. Verifying clean ACPI poweroff via QMP system_powerdown"
send_qmp_powerdown "$QMP_SOCK" || die "failed to deliver QMP system_powerdown"
powered_off=0
for _ in $(seq 1 60); do
  if ! kill -0 "$QEMU_PID" 2>/dev/null; then
    powered_off=1
    break
  fi
  sleep 1
done
if (( powered_off == 0 )); then
  die "guest ignored ACPI system_powerdown and failed to power off within 60s (check HandlePowerKey=poweroff)"
fi
pass "guest cleanly powered off in response to ACPI system_powerdown"

echo "PASS: all QEMU NoCloud boot checks succeeded for $IMAGE_BASE ($ARCH, storage=$STORAGE, vga=$VGA_MODE)"
