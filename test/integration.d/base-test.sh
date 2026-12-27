#!/bin/bash
#
# Shared harness for the integration scenarios in test/integration.d/: QEMU
# lifecycle, QMP screendump + OCR console driving, virtual keystrokes, guest
# SSH, cidata autoinstall, and the reusable base-image contract. Source this
# from a scenario; ./test/integration exports the configuration and ensures
# the base image exists before any scenario runs.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)

# shellcheck disable=SC2154 # set by test/integration or the install-test workflow, which run the scenarios
ISO="$OMARCHY_INTEGRATION_ISO"
SSH_PORT="${OMARCHY_INTEGRATION_SSH_PORT:-2322}"
MEMORY="${OMARCHY_INTEGRATION_MEMORY:-8192}"
INSTALL_TIMEOUT="${OMARCHY_INTEGRATION_INSTALL_TIMEOUT:-2400}"
# cache=none keeps the host page cache out of the guest's disk writes, so
# install times measure the installer rather than the host (CI sets it).
DISK_CACHE="${OMARCHY_INTEGRATION_DISK_CACHE:-}"
NO_PREVIEW="${OMARCHY_INTEGRATION_NO_PREVIEW:-false}"
# true when the ISO is a shipped release rather than a build of this tree:
# what only this tree's installer does is then noted instead of checked.
RELEASE_ISO="${OMARCHY_INTEGRATION_RELEASE_ISO:-false}"
# The kernel the install asks for: releases before 4.0.4 installed linux, and
# their offline mirror has no linux-omarchy.
INSTALL_KERNEL="${OMARCHY_INTEGRATION_KERNEL:-linux-omarchy}"
[[ $INSTALL_KERNEL =~ ^[a-z0-9-]+$ ]] || { echo "OMARCHY_INTEGRATION_KERNEL is not a package name: $INSTALL_KERNEL" >&2; exit 2; }
# shellcheck disable=SC2034 # read by the scenarios that source this file
BOOT_TIMEOUT=600

GUEST_USER="omarchy"
GUEST_PASSWORD="omarchy"
GUEST_HOSTNAME="omarchy-test"

SCENARIO="${SCENARIO:-$(basename "${0%-test.sh}")}"

# Firmware the VMs boot: uefi (OVMF, the default) or bios (SeaBIOS, legacy).
# BIOS exercises the Limine MBR boot path that only real hardware covered; set
# it with OMARCHY_INTEGRATION_FIRMWARE=bios or the runner's --bios flag. The
# base image and its caches are kept per-firmware so the two never collide.
HOST_ARCH="${OMARCHY_INTEGRATION_ARCH:-$(uname -m)}"
FIRMWARE="${OMARCHY_INTEGRATION_FIRMWARE:-uefi}"
if [[ $HOST_ARCH == aarch64 ]]; then
  # shellcheck source=../../bin/lib/aarch64-firmware.sh
  source "$ROOT/bin/lib/aarch64-firmware.sh"
  aarch64_uefi_firmware || { echo "No aarch64 UEFI firmware found" >&2; exit 1; }
  OVMF_CODE="$AARCH64_UEFI_CODE"
  OVMF_VARS_TEMPLATE="$AARCH64_UEFI_VARS"
  # shellcheck disable=SC2034 # read by scenarios that source this file
  EFI_ARCH="aa64"
  # shellcheck disable=SC2034
  EFI_ARCH_UPPER="AA64"
  # shellcheck disable=SC2034
  SERIAL_DEV="/dev/ttyAMA0"
  CDROM_DEVICE_ARGS=(-device virtio-scsi-pci -device "scsi-cd,drive=cdrom0,bootindex=2")
else
  OVMF_CODE="/usr/share/edk2/x64/OVMF_CODE.4m.fd"
  OVMF_VARS_TEMPLATE="/usr/share/edk2/x64/OVMF_VARS.4m.fd"
  # shellcheck disable=SC2034
  EFI_ARCH="x64"
  # shellcheck disable=SC2034
  EFI_ARCH_UPPER="X64"
  # shellcheck disable=SC2034
  SERIAL_DEV="/dev/ttyS0"
  CDROM_DEVICE_ARGS=(-device "ide-cd,drive=cdrom0,bootindex=2")
fi

# Variant knobs. One ISO can be installed several different ways, and each
# way is a configuration users actually run; keeping them here means a variant
# costs an install, not a second image. Each variant keeps its own base image
# so the scenarios that boot an overlay stay independent.
VARIANT="${OMARCHY_INTEGRATION_VARIANT:-default}"
DISK_GB="${OMARCHY_INTEGRATION_DISK_GB:-40}"
UKI="${OMARCHY_INTEGRATION_UKI:-false}"
# limine asks the install config for Limine, which keeps its UEFI path tested.
# The loader a UEFI install must end up on is that, or what the workflow knows
# the ISO ships (systemd-boot on edge); unset, either passes, as an ISO from a
# channel without omarchy-boot-systemd rightly installs Limine.
BOOT_LOADER="${OMARCHY_INTEGRATION_BOOT_LOADER:-}"
# shellcheck disable=SC2034 # read by the scenarios that source this file
EXPECTED_LOADER="${BOOT_LOADER:-${OMARCHY_INTEGRATION_EXPECTED_LOADER:-}}"
# The console keymap the autoinstall asks for. With the default, us, a dropped
# layout looks the same as a kept one. keymap-locale-test.sh checks that the
# chosen layout reaches the target and the initramfs the LUKS passphrase
# prompt runs from (upstream omarchy#8196); it needs a non-us value here to
# assert anything.
KB_LAYOUT="${OMARCHY_INTEGRATION_KB_LAYOUT:-us}"
# QEMU -cpu model (default host) and extra flags appended to it (e.g. `-aes`
# to test LUKS Adiantum without AES-NI, or `qemu64` when spoofing an Intel
# CPUID on an AMD host).
CPU_MODEL="${OMARCHY_INTEGRATION_CPU_MODEL:-host}"
CPU_FLAGS="${OMARCHY_INTEGRATION_CPU_FLAGS:-}"
# Fake hardware presented to the guest (see test/fake-pci.md and
# bin/omarchy-iso-test): comma-separated VENDOR:DEVICE:CLASS PCI specs via
# vfio-user-pci, DMI type-1 fields (QEMU -smbios type=1,... syntax), an ACPI
# battery/lid SSDT, and comma-separated ACPI _HID devices.
FAKE_PCI="${OMARCHY_INTEGRATION_FAKE_PCI:-}"
SMBIOS="${OMARCHY_INTEGRATION_SMBIOS:-}"
BATTERY="${OMARCHY_INTEGRATION_BATTERY:-false}"
ACPI_HIDS="${OMARCHY_INTEGRATION_ACPI_HIDS:-}"
FAKE_PCI_PIDS=()

# type_text sends key positions over QMP and the guest reads them through its
# own keymap: KB_LAYOUT at the installed system's console, LUKS prompt and
# desktop, us on the live ISO (an autoinstall skips the configurator, the one
# thing there that loads another). TYPE_LAYOUT is the layout being typed
# into; a caller typing into anything else sets it. type_text knows us, uk
# and the letters of de: of what it sends, kbd's uk map moves only @ (Shift+')
# and ~ (Shift+#, the key beside Enter). de swaps y and z, so the passphrase
# "omarchy" is typed on the keys o m a r c h z, and a LUKS prompt that came up
# in us instead reads "omarchz" and does not unlock: an encrypted de install
# that boots proves the prompt has the install's layout. de moves every
# symbol type_text sends as well, and those it refuses. Teach type_text a
# layout's keys before allowing it here.
kb_layout_typeable() {
  case "$1" in
    us | uk | de) ;;
    *)
      echo "OMARCHY_INTEGRATION_KB_LAYOUT=$1: the harness can type only the us, uk and de layouts" >&2
      return 1
      ;;
  esac
}
kb_layout_typeable "$KB_LAYOUT" || exit 1
TYPE_LAYOUT=$KB_LAYOUT

# Every setting that changes what is installed names the base folder, so
# --reuse-base never boots an install made another way. Every install is
# encrypted, and the folder ends in -luks as encrypted ones always did, so a
# saved unencrypted base from before is never reused as one. With the
# defaults it is <iso>-integration-luks, which the nightly and upgrade
# workflows look for. install-test.yml's "Report times" step names it the
# same way.
BASE_DIR="$ROOT/test-runs/$(basename "$ISO" .iso)-integration"
if [[ $FIRMWARE == bios ]]; then
  BASE_DIR+="-bios"
fi
if [[ $INSTALL_KERNEL != linux-omarchy ]]; then
  BASE_DIR+="-kernel-$INSTALL_KERNEL"
fi
if [[ $VARIANT != default ]]; then
  BASE_DIR="$BASE_DIR-$VARIANT"
fi
if [[ $KB_LAYOUT != us ]]; then
  BASE_DIR="$BASE_DIR-kb$KB_LAYOUT"
fi
BASE_DIR+="-luks"
if [[ $UKI == true ]]; then
  BASE_DIR+="-uki"
fi
if [[ $BOOT_LOADER == limine ]]; then
  BASE_DIR+="-limine"
fi
if [[ $DISK_GB != 40 ]]; then
  BASE_DIR+="-${DISK_GB}g"
fi
if [[ -n $CPU_FLAGS ]]; then
  BASE_DIR+="-cpu${CPU_FLAGS//[^a-zA-Z0-9_-]/}"
fi
RUN_DIR="$BASE_DIR/runs/$(date +%Y%m%d-%H%M%S)-$SCENARIO"
BASE_DISK="$BASE_DIR/base.qcow2"
BASE_OVMF="$BASE_DIR/OVMF_VARS.4m.fd"
ACTIVE_OVMF="$BASE_OVMF"
SSH_KEY="$BASE_DIR/id_ed25519"
CIDATA_IMG="$BASE_DIR/cidata.img"
HTTP_PORT=$((SSH_PORT + 1))
HTTP_PID=""

# Scenario extensions to the network stack, appended verbatim (leading comma
# included) to the user netdev and the NIC device: the PXE scenario adds the
# built-in TFTP server to the former and a boot order to the latter.
NETDEV_EXTRA=""
NIC_EXTRA=""

mkdir -p "$BASE_DIR" "$RUN_DIR"

QMP_SOCK=$(mktemp -u "${TMPDIR:-/tmp}/omarchy-integration-qmp.XXXXXX.sock")
PIDFILE="$RUN_DIR/qemu.pid"

FAILURES=0
KNOWN_FAILURES=0
source "$ROOT/test/integration.d/known-failures.sh"

log() {
  printf '\033[1;35m==> %s\033[0m\n' "$1"
}

check() {
  local description="$1" until
  shift

  if "$@" >/dev/null 2>&1; then
    printf 'ok - %s\n' "$description"
  else
    until=$(known_failure_until "$description")
    if [[ -n $until ]]; then
      printf 'not ok - %s # known failure, allowed until %s\n' "$description" "$until"
      ((KNOWN_FAILURES += 1))
    else
      printf 'not ok - %s\n' "$description"
      ((FAILURES += 1))
    fi
    # What was on the screen when it failed. A screen assertion that fails
    # leaves nothing else to look at: the last capture predates it.
    local slug=${description,,}
    slug=${slug//[^a-z0-9]/-}
    vm_running 2>/dev/null && capture_console "failure-check-${slug:0:60}" || true
  fi
}

finish() {
  if ((FAILURES == 0)); then
    if ((KNOWN_FAILURES > 0)); then
      log "$SCENARIO passed with $KNOWN_FAILURES known failure(s). Artifacts: $RUN_DIR"
    else
      log "$SCENARIO passed. Artifacts: $RUN_DIR"
    fi
    # The disk overlays a passed scenario booted are reproducible from the
    # base image and are the bulk of what a run leaves behind (a hibernate
    # overlay carries the memory image); on a ramdisk run directory they
    # are what fills it. Screenshots and logs stay.
    [[ ${OMARCHY_INTEGRATION_KEEP_DISKS:-0} == 1 ]] || rm -f "$RUN_DIR"/*.qcow2
  else
    log "$SCENARIO FAILED: $FAILURES assertion(s). Artifacts: $RUN_DIR"
    # A failed scenario keeps its disks for a look afterwards. A CI host
    # never takes that look (it uploads logs and screenshots, not disks)
    # and a scenario whose failures are known and allowed, such as
    # factory-reset's shared-ESP ones, would otherwise park a full
    # re-install's overlay on the run directory for every scenario after
    # it: with corrupt-image's ISO copy that fills an 18 GB tmpfs.
    [[ ${OMARCHY_INTEGRATION_DISCARD_DISKS:-0} == 1 ]] && rm -f "$RUN_DIR"/*.qcow2
    exit 1
  fi
}

base_image_ready() {
  [[ -f $BASE_DISK && -f $SSH_KEY ]] || return 1
  # UEFI keeps its NVRAM vars alongside the disk; BIOS has none.
  [[ $FIRMWARE != uefi || -f $BASE_OVMF ]]
}

# ---------------------------------------------------------------- vm control

vm_running() {
  [[ -f $PIDFILE ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null
}

qmp() {
  printf '{"execute":"qmp_capabilities"}\n{"execute":%s}\n' "$1" |
    timeout 5 socat -t 2 - "UNIX-CONNECT:$QMP_SOCK" 2>/dev/null || true
}

screendump() {
  qmp "\"screendump\", \"arguments\": {\"filename\": \"$1\"}" >/dev/null
}

capture_console() {
  local name="$1" shot="$RUN_DIR/.capture.ppm"

  sleep 1
  screendump "$shot"
  [[ -s $shot ]] || return 0
  magick "$shot" "$RUN_DIR/$name.png" 2>/dev/null || true
  rm -f "$shot"
}

# What the vCPUs are doing, for a boot that hangs before the kernel prints:
# the installed system boots quiet, so the serial log of a hang stops at the
# firmware starting Limine whether the loader or the kernel stopped. A RIP
# in the kernel's half of the address space (0xffff...) or below it, and
# whether the CPUs halted, tell the two apart.
capture_vm_state() {
  local name="$1" what
  for what in "info status" "info cpus" "info registers -a"; do
    printf '=== %s\n' "$what"
    qmp "\"human-monitor-command\", \"arguments\": {\"command-line\": \"$what\"}" |
      sed -n 's/.*"return": *"\(.*\)".*/\1/p' | sed 's/\\r//g; s/\\n/\n/g'
  done >"$RUN_DIR/$name-vm-state.txt" 2>&1
}

stop_vm() {
  if vm_running; then
    if ! ssh_guest "echo $GUEST_PASSWORD | sudo -S systemctl poweroff" >/dev/null 2>&1; then
      qmp '"system_powerdown"' >/dev/null
    fi

    local waited=0
    while vm_running && ((waited < 15)); do
      sleep 1
      ((waited += 1))
    done

    if vm_running; then
      qmp '"quit"' >/dev/null
      sleep 1
    fi

    if vm_running; then
      kill "$(cat "$PIDFILE")" 2>/dev/null || true
      sleep 1
    fi
  fi

  local pid
  for pid in "${FAKE_PCI_PIDS[@]+"${FAKE_PCI_PIDS[@]}"}"; do
    kill "$pid" 2>/dev/null || true
  done
  FAKE_PCI_PIDS=()
  [[ -z ${QMP_SOCK:-} ]] || rm -f "${QMP_SOCK%.sock}".fakepci*.sock
}

open_screenshots() {
  local entry
  local -a screenshots=()

  while IFS= read -r -d '' entry; do
    screenshots+=("${entry#* }")
  done < <(
    find "$RUN_DIR" -type f \( -name "success-*.png" -o -name "failure-*.png" \) -printf '%T@ %p\0' |
      sort -zn
  )

  (( ${#screenshots[@]} > 0 )) || return 0

  log "Visual review: ${#screenshots[@]} screenshots in $RUN_DIR"
  [[ $NO_PREVIEW == "true" ]] && return 0

  if command -v imv >/dev/null && [[ -n ${WAYLAND_DISPLAY:-}${DISPLAY:-} ]]; then
    setsid -f imv "${screenshots[@]}" >/dev/null 2>&1
  fi
}

cleanup() {
  local status=$?

  [[ -n $HTTP_PID ]] && kill "$HTTP_PID" 2>/dev/null || true
  vm_running && log "Stopping test VM"
  stop_vm
  rm -f "$RUN_DIR/.screen.ppm" "$RUN_DIR/.screen.png"
  open_screenshots
  rmdir "$RUN_DIR" 2>/dev/null || true

  return $status
}
trap cleanup EXIT

start_vm() {
  local disk="$1" serial="$2"
  shift 2
  SERIAL_LOG="$serial"

  # UEFI needs the OVMF firmware pair; BIOS boots QEMU's built-in SeaBIOS with
  # no pflash at all.
  local firmware_args=()
  if [[ $FIRMWARE == uefi ]]; then
    firmware_args=(
      -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE"
      -drive "if=pflash,format=raw,file=$ACTIVE_OVMF"
    )
  fi

  local qemu_bin=qemu-system-x86_64
  local machine_args=(-cpu "${CPU_MODEL:-host}${CPU_FLAGS:+,$CPU_FLAGS}" -enable-kvm -machine "q35,accel=kvm")
  local input_gpu_args=(-device virtio-vga -display none -usb -device usb-tablet)
  if [[ ${HOST_ARCH:-$(uname -m)} == aarch64 ]]; then
    qemu_bin=qemu-system-aarch64
    machine_args=(-cpu "host${CPU_FLAGS:+,$CPU_FLAGS}" -accel kvm -machine "${OMARCHY_INTEGRATION_MACHINE:-virt,gic-version=3,msi=gicv2m,acpi=on}")
    input_gpu_args=(-device virtio-gpu-pci -display none -device qemu-xhci -device usb-kbd -device usb-tablet)
  fi

  local fake_args=() fake_pci_specs=() acpi_hids=() spec sock vendor device class index=0 pid
  for pid in "${FAKE_PCI_PIDS[@]+"${FAKE_PCI_PIDS[@]}"}"; do kill "$pid" 2>/dev/null || true; done
  FAKE_PCI_PIDS=()
  [[ -z ${QMP_SOCK:-} ]] || rm -f "${QMP_SOCK%.sock}".fakepci*.sock

  if [[ -n ${FAKE_PCI:-} ]]; then
    IFS=, read -ra fake_pci_specs <<<"$FAKE_PCI"
    for spec in "${fake_pci_specs[@]}"; do
      [[ -n $spec ]] || continue
      IFS=: read -r vendor device class <<<"$spec"
      [[ $vendor =~ ^[0-9a-fA-F]{4}$ && $device =~ ^[0-9a-fA-F]{4}$ && $class =~ ^[0-9a-fA-F]{6}$ ]] || {
        echo "invalid OMARCHY_INTEGRATION_FAKE_PCI spec: $spec (expected VENDOR:DEVICE:CLASS hex)" >&2
        return 1
      }
    done
  fi

  if [[ -n ${ACPI_HIDS:-} ]]; then
    IFS=, read -ra acpi_hids <<<"$ACPI_HIDS"
  fi
  if [[ ${BATTERY:-false} == true ]] || ((${#acpi_hids[@]})); then
    local dsl="$RUN_DIR/fake-acpi.dsl" i=0 hid
    {
      echo 'DefinitionBlock ("", "SSDT", 2, "OMARCH", "FAKEHW", 1) { Scope (\_SB) {'
      if [[ ${BATTERY:-false} == true ]]; then cat <<'DSL'
  Device (BAT0) { Name (_HID, EisaId ("PNP0C0A")) Name (_UID, One)
    Method (_STA, 0) { Return (0x1F) }
    Method (_BIF, 0) { Return (Package () { 1, 60000, 60000, 1, 12000, 3000, 300, 100, 100, "FAKE-BAT", "0001", "LION", "Omarchy" }) }
    Method (_BST, 0) { Return (Package () { 0, 10000, 48000, 12000 }) }
    Method (_PCL, 0) { Return (Package () { \_SB }) } }
  Device (LID0) { Name (_HID, EisaId ("PNP0C0D")) Method (_LID, 0) { Return (One) } Method (_STA, 0) { Return (0x0F) } }
DSL
      fi
      for hid in "${acpi_hids[@]}"; do
        [[ -n $hid ]] || continue
        printf '  Device (FHD%d) { Name (_HID, "%s") Name (_UID, Zero) Method (_STA, 0) { Return (0x0F) } }\n' "$i" "$hid"
        i=$((i + 1))
      done
      echo "} }"
    } >"$dsl"
    if ! iasl -p "${dsl%.dsl}" "$dsl" >"$RUN_DIR/fake-acpi.log" 2>&1; then
      cat "$RUN_DIR/fake-acpi.log" >&2
      echo "iasl could not compile $dsl" >&2
      return 1
    fi
    fake_args+=(-acpitable "file=${dsl%.dsl}.aml")
    log "Fake ACPI: battery=${BATTERY:-false} hids=${acpi_hids[*]:-none}"
  fi

  if [[ -n ${SMBIOS:-} ]]; then
    fake_args+=(-smbios "type=1,$SMBIOS")
    log "Fake DMI identity: $SMBIOS"
  fi

  for spec in "${fake_pci_specs[@]}"; do
    [[ -n $spec ]] || continue
    IFS=: read -r vendor device class <<<"$spec"
    sock="${QMP_SOCK%.sock}.fakepci$index.sock"
    rm -f "$sock"
    "${VFIO_USER_SERVER:-gpio-pci-idio-16}" "$sock" >/dev/null 2>>"$RUN_DIR/fakepci.log" &
    FAKE_PCI_PIDS+=($!)
    for _ in $(seq 1 50); do [[ -S $sock ]] && break; sleep 0.1; done
    if [[ ! -S $sock ]]; then
      for pid in "${FAKE_PCI_PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
      FAKE_PCI_PIDS=()
      rm -f "${QMP_SOCK%.sock}".fakepci*.sock
      echo "the vfio-user server did not come up for $spec (see test/fake-pci.md)" >&2
      return 1
    fi
    fake_args+=(-device "{\"driver\":\"vfio-user-pci\",\"socket\":{\"path\":\"$sock\",\"type\":\"unix\"},\"x-pci-vendor-id\":$((16#$vendor)),\"x-pci-device-id\":$((16#$device)),\"x-pci-class-code\":$((16#$class))}")
    index=$((index + 1))
  done
  if ((index > 0)); then
    fake_args+=(-object "memory-backend-memfd,id=fakepcimem,size=${MEMORY}M,share=on" -numa "node,memdev=fakepcimem")
    log "Fake PCI hardware: ${fake_pci_specs[*]}"
  fi

  if ! "$qemu_bin" \
    "${machine_args[@]}" \
    -smp "$(nproc)" \
    -m "$MEMORY" \
    "${fake_args[@]}" \
    "${firmware_args[@]}" \
    -drive "file=$disk,format=qcow2,if=none,id=drive0${DISK_CACHE:+,cache=$DISK_CACHE}${OMARCHY_DISK_DRIVE_OPTS:+,$OMARCHY_DISK_DRIVE_OPTS}" \
    -device virtio-blk-pci,drive=drive0,bootindex=1 \
    "${input_gpu_args[@]}" \
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22$NETDEV_EXTRA" \
    -device "virtio-net-pci,netdev=net0$NIC_EXTRA" \
    -qmp "unix:$QMP_SOCK,server,nowait" \
    -serial "file:$serial" \
    -pidfile "$PIDFILE" \
    -daemonize \
    "$@"; then
    for pid in "${FAKE_PCI_PIDS[@]+"${FAKE_PCI_PIDS[@]}"}"; do kill "$pid" 2>/dev/null || true; done
    FAKE_PCI_PIDS=()
    [[ -z ${QMP_SOCK:-} ]] || rm -f "${QMP_SOCK%.sock}".fakepci*.sock
    return 1
  fi
}

# Boot a throwaway overlay of the installed base. The disk gets a per-run
# overlay; the firmware vars need the same isolation or NVRAM state would
# leak between runs.
start_vm_from_base() {
  qemu-img create -f qcow2 -b "$BASE_DISK" -F qcow2 "$RUN_DIR/run.qcow2" >/dev/null
  if [[ $FIRMWARE == uefi ]]; then
    cp "$BASE_OVMF" "$RUN_DIR/OVMF_VARS.4m.fd"
    ACTIVE_OVMF="$RUN_DIR/OVMF_VARS.4m.fd"
  fi
  start_vm "$RUN_DIR/run.qcow2" "$RUN_DIR/serial.log" "$@"
}

# QEMU arguments, one on each line, that make the guest authorize the
# harness's SSH key by itself on a boot that starts without it: a factory
# first boot, whose reset removed the owner, the host keys and sshd's
# enablement, so the harness cannot log in to do it. systemd takes
# credentials from SMBIOS type 11 strings (systemd.io/CREDENTIALS), and its
# debug generator makes units of systemd.extra-unit.* and
# systemd.unit-dropin.* (systemd-debug-generator(8), since 256). The unit
# waits until the first boot's setup has made the owner and finished, then
# does what a person would type at a console. On a boot that already has all
# of it, it changes nothing.
#
# A console login did this before. The setup ends by starting the display
# manager, which takes the screen, and on an install without autologin it
# did so between the login prompt and the username in every run: the
# username went to the desktop and the harness read the desktop for 60 s.
ssh_authorize_smbios() {
  local key script unit dropin
  key=$(<"$SSH_KEY.pub")

  script=$(cat <<SCRIPT
set -eu
until id -u $GUEST_USER >/dev/null 2>&1 && [ ! -e /var/lib/omarchy/provisioning/pending ]; do
  sleep 1
done
home=\$(getent passwd $GUEST_USER | cut -d: -f6)
install -d -m 700 -o $GUEST_USER -g "\$(id -gn $GUEST_USER)" "\$home/.ssh"
grep -qxF "$key" "\$home/.ssh/authorized_keys" 2>/dev/null || echo "$key" >>"\$home/.ssh/authorized_keys"
chown $GUEST_USER: "\$home/.ssh/authorized_keys"
chmod 600 "\$home/.ssh/authorized_keys"
ufw allow from 10.0.2.2 to any port 22 proto tcp
systemctl enable --now sshd.service
SCRIPT
  )
  unit=$(cat <<'UNIT'
[Unit]
Description=Authorize the integration harness's SSH key
ConditionPathExists=!/etc/initrd-release

[Service]
ImportCredential=omarchy-test.authorize-ssh
ExecStart=/bin/bash %d/omarchy-test.authorize-ssh
UNIT
  )
  dropin=$'[Unit]\nWants=omarchy-test-authorize-ssh.service'

  printf -- '-smbios\ntype=11,value=io.systemd.credential.binary:%s=%s\n' \
    omarchy-test.authorize-ssh "$(base64 -w0 <<<"$script")" \
    systemd.extra-unit.omarchy-test-authorize-ssh.service "$(base64 -w0 <<<"$unit")" \
    "systemd.unit-dropin.multi-user.target~omarchy-test" "$(base64 -w0 <<<"$dropin")"
}

# ------------------------------------------------------------ console driver

# Read the guest's screen. A blank read is retried once after waking the
# console: the kernel blanks a VT after ten idle minutes, and a scenario that
# waits that long (corrupt-image and slow-medium wait for an installer to
# stop, which on a busy CI runner takes minutes) then screendumps black and
# every assertion that greps the dashboard fails although the text is there.
# Shift is the wake-up: it unblanks the VT and no dashboard reads it.
ocr_screen() {
  local text
  text=$(ocr_screen_once)
  if [[ -z ${text//[[:space:]]/} ]]; then
    press shift
    sleep 1
    text=$(ocr_screen_once)
  fi
  printf '%s' "$text"
}

ocr_screen_once() {
  local shot="$RUN_DIR/.screen.ppm" prepped="$RUN_DIR/.screen.png"

  screendump "$shot"
  [[ -s $shot ]] || return 0
  # Black on white: the negated grays alone read the focused button on the
  # finished install, dark text on a light bar, as "Reboot Nou".
  # OCR_KMSCON=1 for a screen kmscon draws, the installer's welcome and
  # first-boot setup: at its text size luminance reads "DHH" as "OHH", and it draws
  # the purple headings and prompts as dark as gum asks, where the console
  # brightened them to its palette, so there the gray is the brightest channel,
  # not luminance, and the screen is read as a column of lines, since as one
  # block a lone thin prompt under the logo is dropped. Not for every screen:
  # read that way, Ventoy's menu loses its footer.
  local gray=(-colorspace gray) psm=6
  if [[ -n ${OCR_KMSCON:-} ]]; then
    gray=(-grayscale Brightness) psm=4
  fi
  magick "$shot" "${gray[@]}" -negate -resize 150% -threshold 50% "$prepped" 2>/dev/null || return 0
  tesseract "$prepped" - --psm "$psm" 2>/dev/null || true
}

wait_for_screen() {
  local text="$1" timeout="$2" started=$SECONDS slug

  until grep -qi "$text" <<<"$(ocr_screen)"; do
    if ! vm_running; then
      echo "VM exited while waiting for screen: $text" >&2
      return 1
    fi

    if ((SECONDS - started >= timeout)); then
      slug=${text,,}
      slug=${slug// /-}
      slug=${slug//[^a-z0-9-]/}
      capture_console "failure-waiting-for-$slug"
      echo "Timed out after ${timeout}s waiting for screen: $text" >&2
      return 1
    fi

    sleep 2
  done

  sleep 1
}

press() {
  local part json=""
  local -a parts

  IFS='-' read -ra parts <<<"$1"
  for part in "${parts[@]}"; do
    json+="{\"type\":\"qcode\",\"data\":\"$part\"},"
  done

  qmp "\"send-key\", \"arguments\": {\"keys\": [${json%,}]}" >/dev/null
}

type_text() {
  local text="$1" ch i

  for ((i = 0; i < ${#text}; i++)); do
    ch=${text:i:1}
    if [[ $TYPE_LAYOUT == de ]]; then
      case "$ch" in
        [yY]) ch=$(tr yY zZ <<<"$ch") ;;
        [zZ]) ch=$(tr zZ yY <<<"$ch") ;;
        [a-zA-Z0-9" "]) ;;
        *) echo "type_text: cannot type $ch on the de layout" >&2; return 1 ;;
      esac
    fi
    case "$ch" in
      [a-z0-9]) press "$ch" ;;
      [A-Z]) press "shift-${ch,,}" ;;
      " ") press spc ;;
      .) press dot ;;
      ,) press comma ;;
      -) press minus ;;
      _) press shift-minus ;;
      /) press slash ;;
      :) press shift-semicolon ;;
      "&") press shift-7 ;;
      "=") press equal ;;
      "?") press shift-slash ;;
      "!") press shift-1 ;;
      "~") if [[ $TYPE_LAYOUT == uk ]]; then press shift-backslash; else press shift-grave_accent; fi ;;
      @) if [[ $TYPE_LAYOUT == uk ]]; then press shift-apostrophe; else press shift-2; fi ;;
      *) echo "type_text: unsupported character: $ch" >&2; return 1 ;;
    esac
    sleep 0.05
  done
}

# --------------------------------------------------------------------- guest

GUEST_SSH_OPTS=(
  -o BatchMode=yes
  -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o ConnectTimeout=5
  -o LogLevel=ERROR
)

ssh_guest() {
  ssh -i "$SSH_KEY" -p "$SSH_PORT" "${GUEST_SSH_OPTS[@]}" "$GUEST_USER@127.0.0.1" "$@"
}

ssh_sudo() {
  ssh_guest "echo $GUEST_PASSWORD | sudo -S -p '' bash -c $(printf %q "$1")"
}

# The boot loader the installed system runs. An Omarchy that predates
# omarchy-boot-backend (an ISO built from packages without the systemd-boot
# stack, as CI's edge builds are until it is published) can only be on Limine.
installed_boot_loader() {
  ssh_guest "if command -v omarchy-boot-backend >/dev/null; then omarchy-boot-backend; else echo limine; fi" | tr -d '\r\n'
}

# Answer an encrypted boot's LUKS prompt, given what OCR read off the screen.
# The busybox encrypt hook asks "A password is required to access the root
# volume"; systemd-cryptsetup (a legacy Plymouth pre-built UKI's initramfs)
# asks "Please enter passphrase for disk root". A busybox initramfs (every
# systemd-boot install, every omarchy-splash Limine install, and legacy BIOS
# or rebuilt Limine installs) asks with the splash's field, or Plymouth's
# lock field, under the
# logo: OCR reads the bitmap logo (which can garble with shading/themes into
# "OMARCHY", "OMARCHS", "0MMARCHY", "nmaeryy", "nmAgray", or blank, optionally
# with a 2-letter layout badge like "DE") and no real UI text. Once an encrypted
# run has shown a logo-only screen for two samples in a row, nothing but that
# prompt is listening to the keyboard, so type the passphrase blind. Reject
# real console/UI words so login prompts, "Reboot Now", boot menus, installer
# screens, and errors never receive blind keystrokes. Takes the screen's text,
# the name of the caller's count of logo-only samples and a name for the
# screenshot, and succeeds when it typed the passphrase.
answer_luks_prompt() {
  local text="$1" shot="$3" screen_words=${1//[^[:alpha:]]/}
  local -n logo_samples="$2"

  if grep -qiE "password is required|enter passphrase|unlocking" <<<"$text"; then
    capture_console "success-$shot"
  elif (( ${#screen_words} <= 10 )) && ! grep -qiE "login|reboot|install|error|panic|shell|grub|limine|boot|root|archiso" <<<"$text"; then
    # Require 4 samples for a completely blank screen so early UEFI black frames
    # never trigger a premature unlock cooldown before the splash appears;
    # a rendered logo word unlocks on the 2nd sample (~2 s).
    local needed=2
    [[ -n $screen_words ]] || needed=4
    ((++logo_samples >= needed)) || return 1
    capture_console "success-$shot-blind"
    logo_samples=0
  else
    logo_samples=0
    return 1
  fi
  type_text "$GUEST_PASSWORD"
  press ret
}

# The deadline is wall-clock: under QEMU user networking every attempt can
# spend its whole ConnectTimeout waiting for a banner, so counting only the
# sleeps let a "300 s" wait run for ten minutes or more, silently.
wait_for_ssh() {
  local timeout="$1" failure_name="${2:-failure-ssh-timeout}"
  # shellcheck disable=SC2034 # answer_luks_prompt counts in logo_screens
  local started=$SECONDS next_note=30 next_unlock=0 logo_screens=0 unlock_attempts=0 progress_name

  while ! ssh_guest true 2>/dev/null; do
    if ! vm_running; then
      echo "VM exited while waiting for SSH" >&2
      return 1
    fi

    # Every boot of an install stops in the initramfs asking for the
    # passphrase, scenario overlays included. Poll at the loop cadence so boot
    # timing does not absorb 15-30 s of harness sleep, cool down for 15 s after
    # typing so LUKS has time to unlock, and fail fast if it never unlocks.
    if ((SECONDS - started >= next_unlock)); then
      if ((unlock_attempts >= 5)); then
        capture_console "$failure_name"
        capture_vm_state "$failure_name"
        echo "LUKS prompt did not unlock after ${unlock_attempts} attempts" >&2
        return 1
      fi
      if answer_luks_prompt "$(ocr_screen)" logo_screens boot-luks-prompt; then
        ((++unlock_attempts))
        next_unlock=$((SECONDS - started + 15))
      fi
    fi

    if ((SECONDS - started >= timeout)); then
      capture_console "$failure_name"
      capture_vm_state "$failure_name"
      echo "Timed out after ${timeout}s waiting for SSH" >&2
      return 1
    fi

    if ((SECONDS - started >= next_note)); then
      printf -v progress_name 'waiting-ssh-%04ds' "$((SECONDS - started))"
      capture_console "$progress_name"
      echo "    ... waiting for SSH ($((SECONDS - started))s)"
      ((next_note += 30))
    fi

    sleep 2
  done
}

# Root SSH into the live ISO itself (not the installed system). The live root
# runs sshd and autologs in on tty1 with an empty password, but sshd refuses
# empty passwords, so authorize our key by a console login, on tty3 and up
# (tty1 is the installer's).
ssh_live_root() {
  ssh -i "$SSH_KEY" -p "$SSH_PORT" \
    -o BatchMode=yes \
    -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=5 \
    -o LogLevel=ERROR \
    "root@127.0.0.1" "$@"
}

# Root SSH on a live ISO booted with the cidata drive, whose user-data
# authorizes the key (build_cidata). The VM also needs LIVE_CIDATA_SMBIOS:
# cloud-init's generator runs ds-identify before a USB drive has appeared,
# finds no datasource and leaves cloud-init off for the boot; the DMI serial
# ds=nocloud tells it NoCloud is there, and NoCloud then finds the drive.
# Nothing in the ISO or the install reads the serial.
# shellcheck disable=SC2034 # read by the scenarios that source this file
LIVE_CIDATA_SMBIOS=(-smbios "type=1,serial=ds=nocloud")
wait_for_live_root_ssh() {
  local timeout="$1" started=$SECONDS
  # By the clock: a refused attempt can itself take ConnectTimeout.
  until ssh_live_root true 2>/dev/null; do
    if ! vm_running; then
      echo "VM exited while waiting for live root SSH" >&2
      return 1
    fi
    if ((SECONDS - started >= timeout)); then
      capture_console "failure-live-ssh-timeout"
      echo "Timed out after ${timeout}s waiting for root SSH on the live ISO" >&2
      return 1
    fi
    sleep 1
  done
  capture_console "success-live-root-ssh"
}

# How many menus GRUB has drawn on the VM start_vm last booted, while it is
# still at one: it draws them on the serial console as well, each under a
# "GNU GRUB" header, and says "Booting `<entry>'" when its countdown boots
# one (a key that boots one leaves no such line). 0 once it has said so, and
# for a hidden menu, which draws nothing there.
grub_menus_waiting() {
  local markers=""
  [[ -n ${SERIAL_LOG:-} && -f $SERIAL_LOG ]] && markers=$(grep -aoE 'GNU GRUB|Booting `' "$SERIAL_LOG")
  if [[ ${markers##*$'\n'} == "GNU GRUB" ]]; then
    grep -c "GNU GRUB" <<<"$markers"
  else
    echo 0
  fi
}

bootstrap_live_root_ssh() {
  # The live ISO's console is us, whatever layout the install was given.
  local TYPE_LAYOUT=us

  log "Authorizing root SSH on the live ISO via console login"

  mkdir -p "$BASE_DIR/www"
  cat >"$BASE_DIR/www/bootstrap-live" <<EOF
mkdir -p /root/.ssh && chmod 700 /root/.ssh
echo "$(cat "$SSH_KEY.pub")" >>/root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
EOF

  (cd "$BASE_DIR/www" && exec python3 -m http.server "$HTTP_PORT" --bind 127.0.0.1 >/dev/null 2>&1) &
  HTTP_PID=$!

  if [[ $FIRMWARE == bios ]]; then
    # ISOLINUX cancels its auto-boot countdown on any keystroke, so the
    # ctrl-alt-f3 below would strand the VM at the boot menu. Commit the
    # highlighted default (the install medium) with Enter first; a few presses
    # catch the menu whenever it renders, and once booted they are harmless
    # newlines (still well before the installer dashboard comes up).
    local i
    for i in 1 2 3; do press ret; sleep 2; done
  fi

  # The live boot can switch the VT back to tty1 after the login prompt has
  # shown on the spare one: on a run of used-disk, "root", Return and this
  # curl line all went into the installer's wizard on tty1, and the scenario
  # timed out waiting for a command that never ran. So a root prompt must be
  # on screen before the command is typed, the VT is selected again right
  # before each line, and an attempt that still loses its console moves to a
  # fresh getty (tty3, tty4, tty5).
  local attempt vt waited deadline seen menus answered=0 up=false
  local login_timeout=${LIVE_CONSOLE_TIMEOUT:-300}
  local max_attempts=${LIVE_SSH_ATTEMPTS:-3}
  for ((attempt = 1; attempt <= max_attempts; attempt++)); do
    vt=$((attempt + 2))
    waited=0
    while true; do
      if ! vm_running; then
        kill "$HTTP_PID" 2>/dev/null || true
        HTTP_PID=""
        echo "VM exited while waiting for a live console login prompt" >&2
        return 1
      fi
      press "ctrl-alt-f$vt"
      sleep 4
      seen=$(ocr_screen)
      grep -qi "login:" <<<"$seen" && break
      # On x86_64 GRUB shows its menu for 3 s and stops counting at the first
      # key, which the press above can be: boot the entry it highlights,
      # Install, as the timeout would have. OCR is no signal for that menu (it
      # has read the header as "GHU GRUE"); the serial console is, where GRUB
      # draws it too: one Return for each menu drawn there, since the boot
      # that follows leaves no line to say the menu is gone. A menu that
      # draws on the screen alone is left to OCR.
      menus=$(grub_menus_waiting)
      if ((menus > answered)) || grep -q "GNU GRUB" <<<"$seen"; then
        press ret
        answered=$menus
      fi
      ((waited += 8))

      if ((waited >= login_timeout)); then
        capture_console "failure-live-console-timeout"
        kill "$HTTP_PID" 2>/dev/null || true
        HTTP_PID=""
        echo "Timed out waiting for a live console login prompt" >&2
        return 1
      fi
      sleep 4
    done

    press "ctrl-alt-f$vt"
    type_text root
    press ret
    sleep 2
    # The password is empty; login may still prompt for it.
    grep -qi "password" <<<"$(ocr_screen)" && { press ret; sleep 2; }
    # The shell prompt, root@archiso ~ #. OCR reads its red "root@" as
    # noise, so match the rest: the login banner, "archiso login:", has no #.
    if ! wait_for_screen "archiso [^l]*#" 30; then
      log "No root prompt on tty$vt (attempt $attempt); retrying on the next VT"
      continue
    fi

    press "ctrl-alt-f$vt"
    type_text "curl -fsS http://10.0.2.2:$HTTP_PORT/bootstrap-live -o /tmp/bs && bash /tmp/bs"
    press ret

    # By the clock: a refused attempt can itself take ConnectTimeout.
    deadline=$((SECONDS + 60))
    until ssh_live_root true 2>/dev/null && up=true; do
      if ! vm_running; then
        kill "$HTTP_PID" 2>/dev/null || true
        HTTP_PID=""
        echo "VM exited while waiting for live root SSH" >&2
        return 1
      fi
      ((SECONDS >= deadline)) && break
      sleep 2
    done
    [[ $up == true ]] && break
    capture_console "failure-live-ssh-timeout-$attempt"
    log "Root SSH did not come up after the console login on tty$vt (attempt $attempt); retrying on the next VT"
  done
  if [[ $up != true ]]; then
    kill "$HTTP_PID" 2>/dev/null || true
    HTTP_PID=""
    echo "Live root SSH bootstrap failed after $max_attempts console login(s)" >&2
    return 1
  fi
  capture_console "success-live-root-ssh"

  kill "$HTTP_PID" 2>/dev/null || true
  HTTP_PID=""
  press ctrl-alt-f1
}

# ---------------------------------------------------------- cidata autoinstall

# The configurator's own output files, synthesized for the 40G virtio disk the
# VM boots from. Sizing mirrors the configurator: 1MiB gap, 2GiB ESP, the rest
# btrfs minus the GPT backup reserve.
# The live ISO's cloud-init reads a CIDATA volume as NoCloud: this
# user-data gives the live system's root the harness key at boot, so a
# scenario with the drive reaches it over SSH without typing on a console the
# installer can take back, and before an unattended install that is over in
# seconds has rebooted it away. The image's cloud.cfg has disable_root: true,
# which wraps root's key in a "log in as the default user" command, and
# creates a default user; neither is wanted here. The installer copies only
# its own files off the drive, and the installed system has no cloud-init, so
# none of this reaches it.
cidata_cloud_init() {
  local dir="$1"
  printf 'instance-id: omarchy-integration\n' >"$dir/meta-data"
  printf '#cloud-config\nusers: []\ndisable_root: false\nssh_authorized_keys:\n  - %s\n' \
    "$(cat "$SSH_KEY.pub")" >"$dir/user-data"
}

build_cidata() {
  local dir="$BASE_DIR/cidata" hash encryption_config credentials_encryption
  local disk_bytes=$((DISK_GB * 1024 * 1024 * 1024))
  local mib=$((1024 * 1024)) gib=$((1024 * 1024 * 1024))
  local boot_start=$mib boot_size=$((2 * gib))
  local main_start=$((boot_size + boot_start))
  local main_size=$((disk_bytes - main_start - mib))

  rm -rf "$dir"
  mkdir -p "$dir"

  hash=$(openssl passwd -6 "$GUEST_PASSWORD")

  # The obj_id is the main partition's, as written below: archinstall encrypts
  # partitions by identity, not by path. The passphrase also has to be in the
  # credentials, exactly where the configurator puts it: archinstall reads the
  # encryption password from there, and a disk_encryption block without one
  # would format no LUKS at all, so the installer refuses it.
  credentials_encryption="    \"encryption_password\": $(jq -Rn --arg v "$GUEST_PASSWORD" '$v'),"
  encryption_config=$(
    cat <<EOF
,
        "disk_encryption": {
            "encryption_type": "luks",
            "lvm_volumes": [],
            "iter_time": 2000,
            "partitions": [ "8c2c2b92-1070-455d-b76a-56263bab24aa" ],
            "encryption_password": $(jq -Rn --arg v "$GUEST_PASSWORD" '$v')
        }
EOF
  )

  cat >"$dir/user_credentials.json" <<EOF
{
$credentials_encryption
    "root_enc_password": $(jq -Rn --arg v "$hash" '$v'),
    "users": [
        {
            "enc_password": $(jq -Rn --arg v "$hash" '$v'),
            "groups": [],
            "sudo": true,
            "username": "$GUEST_USER"
        }
    ]
}
EOF

  local efi_arch="x64" mirror_servers
  if [[ ${HOST_ARCH:-$(uname -m)} == aarch64 ]]; then
    efi_arch="aa64"
    mirror_servers='            {"url": "https://arm-mirror.omarchy.org/$arch/$repo"}'
  else
    mirror_servers='            {"url": "https://mirror.omarchy.org/$repo/os/$arch"},
            {"url": "https://mirror.rackspace.com/archlinux/$repo/os/$arch"},
            {"url": "https://geo.mirror.pkgbuild.com/$repo/os/$arch"}'
  fi

  cat >"$dir/user_configuration.json" <<EOF
{
    "app_config": null,
    "archinstall-language": "English",
    "auth_config": {},
    "audio_config": { "audio": "pipewire" },
    "bootloader_config": { "bootloader": "Limine", "uki": $UKI, "removable": false },
    "custom_commands": [],
    "omarchy_install": {
        "mode": "full_disk",
        "defer_provisioning": false,
        "target_mount": "/mnt",
        "boot": {
            "esp_mount": "/boot",
            "esp_path": "/EFI/limine",
            "efi_binary": "limine_${efi_arch}.efi",
            "enable_fallback": true$([[ $BOOT_LOADER == limine ]] && printf ',\n            "loader": "limine"')
        },
        "storage": { "kernel": "$INSTALL_KERNEL" }
    },
    "disk_config": {
        "config_type": "default_layout",
        "device_modifications": [
            {
                "device": "/dev/vda",
                "partitions": [
                    {
                        "btrfs": [],
                        "dev_path": null,
                        "flags": [ "boot", "esp" ],
                        "fs_type": "fat32",
                        "mount_options": [],
                        "mountpoint": "/boot",
                        "obj_id": "ea21d3f2-82bb-49cc-ab5d-6f81ae94e18d",
                        "size": { "sector_size": { "unit": "B", "value": 512 }, "unit": "B", "value": $boot_size },
                        "start": { "sector_size": { "unit": "B", "value": 512 }, "unit": "B", "value": $boot_start },
                        "status": "create",
                        "type": "primary"
                    },
                    {
                        "btrfs": [
                            { "mountpoint": "/", "name": "@" },
                            { "mountpoint": "/home", "name": "@home" },
                            { "mountpoint": "/var/log", "name": "@log" },
                            { "mountpoint": "/var/cache/pacman/pkg", "name": "@pkg" }
                        ],
                        "dev_path": null,
                        "flags": [],
                        "fs_type": "btrfs",
                        "mount_options": [ "noatime", "compress=zstd:1" ],
                        "mountpoint": null,
                        "obj_id": "8c2c2b92-1070-455d-b76a-56263bab24aa",
                        "size": { "sector_size": { "unit": "B", "value": 512 }, "unit": "B", "value": $main_size },
                        "start": { "sector_size": { "unit": "B", "value": 512 }, "unit": "B", "value": $main_start },
                        "status": "create",
                        "type": "primary"
                    }
                ],
                "wipe": true
            }
        ]$encryption_config
    },
    "hostname": "$GUEST_HOSTNAME",
    "kernels": [ "$INSTALL_KERNEL" ],
    "network_config": { "type": "iso" },
    "ntp": true,
    "parallel_downloads": 8,
    "script": null,
    "services": [],
    "swap": true,
    "timezone": "UTC",
    "locale_config": { "kb_layout": "$KB_LAYOUT", "sys_enc": "UTF-8", "sys_lang": "en_US.UTF-8" },
    "mirror_config": {
        "custom_repositories": [],
        "custom_servers": [
$mirror_servers
        ],
        "mirror_regions": {},
        "optional_repositories": []
    },
    "packages": [
        "base-devel",
        "git",
        "omarchy-keyring",
        "$SETTINGS_PACKAGE",
        "$RUNTIME_PACKAGE"
    ],
    "profile_config": { "gfx_driver": null, "greeter": null, "profile": {} },
    "version": "3.0.9"
}
EOF

  # This tree's installer ignores it. A released ISO (--release-iso) reads it
  # to know the install is encrypted, for its autologin and boot checks.
  echo true >"$dir/user_encrypt_installation.txt"
  cp "$SSH_KEY.pub" "$dir/authorized_keys"

  cidata_cloud_init "$dir"

  rm -f "$CIDATA_IMG"
  truncate -s 4M "$CIDATA_IMG"
  mkfs.vfat -n CIDATA "$CIDATA_IMG" >/dev/null
  mcopy -i "$CIDATA_IMG" "$dir"/* ::/
}

# The edge/dev/local ISO installs the -dev packages, as builder/build-iso.sh
# picks them; a stable ISO the plain ones. An aarch64 image with the RTX Spark debug
# key says -devssh in its name, which is no channel.
detect_packages() {
  local name
  name=$(basename "$ISO")
  name=${name/-devssh/}
  RUNTIME_PACKAGE=omarchy-dev
  SETTINGS_PACKAGE=omarchy-settings-dev
  if [[ $name != *edge* && $name != *dev* && $name != *local* && $name != *pr* ]]; then
    RUNTIME_PACKAGE=omarchy
    SETTINGS_PACKAGE=omarchy-settings
  fi
}

# The firmware names what it starts on the serial port: the ISO's medium while
# the installer runs, the installed disk's boot loader once the install is over.
installed_system_started() {
  grep -aqE 'starting Boot.*"(Limine|Omarchy Boot)"' "$1" 2>/dev/null && return 0
  # Fallback UEFI boots (such as full-nvram booting EFI/BOOT/BOOTX64.EFI) have
  # no named NVRAM entry; a second BdsDxe boot line marks the post-install reboot.
  local count
  count=$(grep -ac 'BdsDxe: starting Boot' "$1" 2>/dev/null) || true
  (( ${count:-0} >= 2 ))
}

# Save the live ISO's installer log, state, kernel/journal logs, target disks,
# and USB/cidata visibility best-effort after an unattended install stops,
# drops to the greeter, or times out before the installed system boots.
# Pass "bounded" when the guest may not be at a live console (e.g. a timeout
# on BIOS/PXE or a hung firmware/kernel) so console login caps quickly instead
# of waiting 300 s.
collect_live_failure_artifacts() {
  local mode="${1:-}"
  [[ -n ${RUN_DIR:-} ]] || return 0
  declare -F ssh_live_root >/dev/null || return 0
  if declare -F vm_running >/dev/null && ! vm_running 2>/dev/null; then
    return 0
  fi

  # The unattended path does not authorize root SSH on the live ISO, so
  # without this the log copies below come back empty.
  if ! ssh_live_root true 2>/dev/null; then
    if declare -F bootstrap_live_root_ssh >/dev/null; then
      if [[ $mode == bounded ]]; then
        LIVE_CONSOLE_TIMEOUT=24 LIVE_SSH_ATTEMPTS=1 bootstrap_live_root_ssh 2>/dev/null || true
      else
        bootstrap_live_root_ssh 2>/dev/null || true
      fi
    fi
    ssh_live_root true 2>/dev/null || return 0
  fi

  ssh_live_root "cat /var/log/omarchy-install.log" >"$RUN_DIR/omarchy-install.log" 2>/dev/null || true
  ssh_live_root "cat /run/omarchy-install/state.json" >"$RUN_DIR/state.json" 2>/dev/null || true
  # What the kernel saw: an I/O error in the installer is only explainable
  # with the block and filesystem messages behind it.
  ssh_live_root "dmesg" >"$RUN_DIR/dmesg.txt" 2>/dev/null || true
  ssh_live_root "journalctl -b --no-pager -o short-precise | tail -n 400" >"$RUN_DIR/journal-tail.txt" 2>/dev/null || true
  ssh_live_root "lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS; df -h /mnt /mnt/boot 2>/dev/null; btrfs device stats /mnt 2>/dev/null" >"$RUN_DIR/target-state.txt" 2>/dev/null || true
  # Live root's login shell is zsh (NOMATCH enabled), so run under bash with
  # nullglob: an unbound USB interface with no host* child yet must still print.
  ssh_live_root "bash -c 'shopt -s nullglob; ls -la /dev/disk/by-label /run/cidata 2>&1; lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,TRAN,MOUNTPOINTS 2>&1; lsusb 2>&1 || true; for d in /sys/bus/usb/devices/*:*; do [ -r \"\$d/bInterfaceClass\" ] && [ \"\$(cat \"\$d/bInterfaceClass\")\" = \"08\" ] && echo \"\$d drv=\$(readlink \"\$d/driver\" 2>/dev/null || echo none) hosts=\$(echo \"\$d\"/host*)\"; done'" >"$RUN_DIR/live-usb-cidata.txt" 2>/dev/null || true
}

# Wait out an unattended cidata install to its reboot into the installed
# system: SSH answering as the guest user is the success signal (cidata's
# authorized_keys enables sshd there, and the live environment has no such
# user, so there is no false positive from the installer phase). Presses the
# Reboot Now prompt if one appears. Screenshot names take the given prefix so
# each caller's artifacts stay apart; on a stopped install, greeter fallback,
# or pre-reboot timeout the live system's log and state are saved best-effort
# (root SSH may not be authorized yet). Given the VM's serial log, it also says
# when the install is over and the first boot is what is being waited for.
wait_for_unattended_install() {
  local prefix="$1" serial_log="${2:-}"
  local started=$SECONDS elapsed=0 next_shot=0 next_note=0 next_unlock=0
  local post_reboot_timeout="${BOOT_TIMEOUT:-300}"
  # shellcheck disable=SC2034 # answer_luks_prompt counts in blank_screens
  local text progress_name blank_screens=0 greeter_screens=0 unlock_attempts=0 saw_installer=0 first_boot_at=""

  log "Waiting for the unattended install to finish (timeout ${INSTALL_TIMEOUT}s)"
  while true; do
    if ssh_guest true 2>/dev/null; then
      log "Install finished and rebooted into the installed system."
      capture_console "success-$prefix-first-boot"
      return 0
    fi

    elapsed=$((SECONDS - started))

    # Once the installed system has started, the install is over and what is
    # being waited for is the first boot: say so, or a hung first boot reads
    # as a slow install. Track this before timeout/greeter checks so a post-
    # reboot timeout never tries to inspect the live ISO.
    if [[ -n $serial_log && -z $first_boot_at ]] && installed_system_started "$serial_log"; then
      first_boot_at=$elapsed
      log "Install finished after about ${elapsed}s. Waiting for the installed system's first boot."
    fi

    # Checked first, so every branch below that types and waits (the
    # passphrase prompts) counts against the budget too. Once the installed
    # system has started, cap first boot to post_reboot_timeout instead of
    # burning the entire install budget on a hung unlock or boot.
    if [[ -n $first_boot_at ]] && ((elapsed - first_boot_at >= post_reboot_timeout)); then
      capture_console "failure-$prefix-timeout"
      if declare -F capture_vm_state >/dev/null; then
        capture_vm_state "failure-$prefix-timeout" || true
      fi
      echo "Timed out after ${post_reboot_timeout}s waiting for first boot" >&2
      return 1
    fi
    if ((elapsed >= INSTALL_TIMEOUT)); then
      capture_console "failure-$prefix-timeout"
      if declare -F capture_vm_state >/dev/null; then
        capture_vm_state "failure-$prefix-timeout" || true
      fi
      if [[ -z $first_boot_at ]] && declare -F collect_live_failure_artifacts >/dev/null; then
        collect_live_failure_artifacts bounded
      fi
      echo "Timed out after ${INSTALL_TIMEOUT}s waiting for install" >&2
      return 1
    fi

    text=$(ocr_screen)

    # If the live ISO missed the cidata drive it drops to the interactive
    # greeter instead of starting an unattended install. Require two
    # consecutive samples so a caller that just restarted the installer from a
    # greeter screen (full-nvram) does not trip on stale text during poll 0.
    if [[ -z $first_boot_at ]] && grep -qiE "Press Return to Start Install|Start Install|Linux by [DO]HH|Select keyboard layout" <<<"$text"; then
      # shellcheck disable=SC2034 # answer_luks_prompt counts in blank_screens
      blank_screens=0
      if ((++greeter_screens >= 2)); then
        capture_console "failure-$prefix-greeter"
        if declare -F collect_live_failure_artifacts >/dev/null; then
          collect_live_failure_artifacts
        fi
        echo "Unattended install fell back to the interactive greeter (cidata drive missed) — artifacts saved to ${RUN_DIR:-unknown}" >&2
        return 1
      fi
    else
      greeter_screens=0

      # The install reboots into a passphrase prompt, which nothing else in
      # an unattended run is there to answer. On UEFI with a serial log, wait
      # until the installed boot loader has started (first_boot_at) so slow
      # live-ISO boots (e.g. USB2) never burn unlock attempts before reboot.
      # Cool down 15 s after typing and fail fast if repeated unlocks stick.
      if grep -qiE "Tip:|Installing|Reboot Now" <<<"$text"; then
        saw_installer=1
      fi
      if [[ -n $first_boot_at || $saw_installer == 1 || -z $serial_log || ${FIRMWARE:-uefi} == bios ]]; then
        if ((elapsed >= next_unlock)); then
          if ((unlock_attempts >= 5)); then
            capture_console "failure-$prefix-luks-stuck"
            if declare -F capture_vm_state >/dev/null; then
              capture_vm_state "failure-$prefix-luks-stuck" || true
            fi
            echo "LUKS prompt did not unlock after ${unlock_attempts} attempts" >&2
            return 1
          fi
          if answer_luks_prompt "$text" blank_screens install-luks-prompt; then
            ((++unlock_attempts))
            next_unlock=$((SECONDS - started + 15))
            sleep 2
            continue
          elif ((blank_screens == 0)); then
            unlock_attempts=0
          fi
        fi
      fi
    fi

    if grep -qi "Reboot Now" <<<"$text"; then
      log "Install finished. Confirming the reboot prompt."
      capture_console "success-$prefix-reboot"
      press ret
    fi

    if grep -qi "installation stopped" <<<"$text"; then
      capture_console "failure-$prefix-stopped"
      if declare -F collect_live_failure_artifacts >/dev/null; then
        collect_live_failure_artifacts
      fi
      echo "Install failed — artifacts saved to ${RUN_DIR:-unknown}" >&2
      return 1
    fi

    if ! vm_running; then
      echo "VM exited during install" >&2
      return 1
    fi

    # A line every 30 s so a slow runner never looks hung; a screenshot of
    # the installer's dashboard every 2 min, which is enough to see progress.
    if ((elapsed >= next_shot)); then
      printf -v progress_name 'success-%s-progress-%04ds' "$prefix" "$elapsed"
      capture_console "$progress_name"
      while ((next_shot <= elapsed)); do
        ((next_shot += 120))
      done
    fi
    if ((elapsed >= next_note)); then
      if [[ -n $first_boot_at ]]; then
        echo "    ... first boot ($((elapsed - first_boot_at))s, install took about ${first_boot_at}s)"
      else
        echo "    ... installing (${elapsed}s)"
      fi
      while ((next_note <= elapsed)); do
        ((next_note += 30))
      done
    fi

    if [[ -n $first_boot_at ]]; then
      sleep 2
    else
      sleep 10
    fi
  done
}

# Boot the ISO with the cidata drive onto <disk> and wait until the installed
# system answers SSH, as install_phase does for the base image. Returns
# non-zero when the installer stops or times out (used-disk).
install_unattended() {
  local disk="$1" serial="$2"

  start_vm "$disk" "$serial" \
    -drive "file=$ISO,media=cdrom,if=none,format=raw,id=cdrom0" \
    "${CDROM_DEVICE_ARGS[@]}" \
    -drive "file=$CIDATA_IMG,format=raw,if=none,id=cidata" \
    -device usb-storage,drive=cidata

  wait_for_unattended_install install "$serial"
}

# The installer marks updates as applied after its last pacman transaction,
# so the first boot must skip every ConditionNeedsUpdate= unit; a "yes" is
# 1-2 s of repeated work on every fresh install. A released ISO from before
# that change runs them and can no longer be changed: installed only to
# start an upgrade from, its first boot is noted, not failed.
check_first_boot_update_units() {
  local units="$1"

  grep -q '^ConditionResult=yes' "$units" 2>/dev/null || return 0
  echo "First boot ran the ConditionNeedsUpdate= units (see $units)" >&2
  [[ $RELEASE_ISO == true ]]
}

# Guard the install hot path on edge/rehearsal builds from this tree: default
# UEFI installs must reuse the pre-built initramfs/UKI, helpers/flush-packages.sh
# must not run deferred pacman installs on generic VM hardware, and Configuring
# system / Finalize boot must stay within their phase budgets on the default
# variant. Stable, rc, and released ISOs are noted, not failed.
check_install_fast_path() {
  local log="$1" timing="$2" fail=0 flush_pkgs config_s boot_s iso_name=""
  local max_config_s=2.5 max_boot_s=5.0
  local expect_prebuilt=0 check_budgets=0

  if [[ -n ${ISO:-} ]]; then
    iso_name=$(basename "$ISO")
    iso_name=${iso_name/-devssh/}
  fi

  if [[ $iso_name != *-snapdragon* && ${FIRMWARE:-uefi} == uefi && ${KB_LAYOUT:-us} == us && \
        ${INSTALL_KERNEL:-linux-omarchy} == linux-omarchy && -z ${PLATFORM:-} ]]; then
    expect_prebuilt=1
    if [[ ${VARIANT:-default} == default && -z ${OMARCHY_ISO_THROTTLE_BPS:-} && -z ${CPU_FLAGS:-} ]]; then
      check_budgets=1
    fi
  fi

  if [[ ! -s $log ]]; then
    echo "Install fast-path check: missing or empty $log" >&2
    fail=1
  else
    if (( expect_prebuilt )) && ! grep -aEq '› (using pre-built initramfs for |deployed pre-built UKI \()' "$log"; then
      echo "Install did not reuse the pre-built initramfs/UKI (see $log)" >&2
      fail=1
    fi
    if ! flush_pkgs=$(awk '
      /Starting: \/usr\/share\/omarchy\/install\/helpers\/flush-packages\.sh/ { in_flush = 1; next }
      /Completed: \/usr\/share\/omarchy\/install\/helpers\/flush-packages\.sh/ { in_flush = 0; next }
      in_flush && /Packages \(/ { print }
    ' "$log"); then
      echo "Install fast-path check: failed to scan $log" >&2
      fail=1
    elif [[ -n $flush_pkgs ]]; then
      echo "Install ran deferred pacman packages in helpers/flush-packages.sh: $flush_pkgs" >&2
      fail=1
    fi
  fi

  if (( check_budgets )); then
    if [[ ! -s $timing ]]; then
      echo "Install fast-path check: missing or empty $timing" >&2
      fail=1
    else
      if ! config_s=$(jq -er '[.phases[]? | select(.name == "Configuring system") | .elapsed | select(type == "number" and . >= 0 and . < 1e9)] | first // error' "$timing" 2>/dev/null) ||
         LC_ALL=C awk -v got="$config_s" -v max="$max_config_s" 'BEGIN { exit !(got + 0 > max + 0) }'; then
        echo "Configuring system took ${config_s:-missing}s (budget ${max_config_s}s; see $timing)" >&2
        fail=1
      fi
      if ! boot_s=$(jq -er '[.phases[]? | select(.name == "Finalizing boot and user") | ((.steps[]? | select(.name == "Finalize boot") | .elapsed), .elapsed) | select(type == "number" and . >= 0 and . < 1e9)] | first // error' "$timing" 2>/dev/null) ||
         LC_ALL=C awk -v got="$boot_s" -v max="$max_boot_s" 'BEGIN { exit !(got + 0 > max + 0) }'; then
        echo "Finalize boot took ${boot_s:-missing}s (budget ${max_boot_s}s; see $timing)" >&2
        fail=1
      fi
    fi
  fi

  (( fail == 0 )) && return 0
  if [[ ${RELEASE_ISO:-false} == true ]]; then
    return 0
  fi
  if [[ -n $iso_name && $iso_name != *edge* && $iso_name != *rehearsal* && \
        $iso_name != *dev* && $iso_name != *local* && $iso_name != *pr* ]]; then
    return 0
  fi
  return 1
}

install_phase() {
  log "Installing $(basename "$ISO") unattended via cidata (headless)"

  [[ -f $SSH_KEY ]] || ssh-keygen -t ed25519 -N "" -q -C "omarchy-integration" -f "$SSH_KEY"
  detect_packages
  build_cidata

  # Build under a staging name: the finished base is promoted only after a
  # clean shutdown, so a failed install can never pass for a reusable base.
  rm -f "$BASE_DISK" "$BASE_DISK.building"
  qemu-img create -f qcow2 "$BASE_DISK.building" "${DISK_GB}G" >/dev/null
  if [[ $FIRMWARE == uefi ]]; then
    cp "$OVMF_VARS_TEMPLATE" "$BASE_OVMF"
    ACTIVE_OVMF="$BASE_OVMF"
  fi

  # Boot the ISO from an optical drive under both firmwares: OVMF and SeaBIOS
  # both boot an ide-cd reliably, and the boot-medium type has no bearing on
  # what the BIOS run exercises (Limine's MBR install and boot). SeaBIOS will
  # not boot the isohybrid image off a fallback USB device here, so USB is not
  # worth the flakiness. The copytoram-off / USB path is covered by unit tests.
  start_vm "$BASE_DISK.building" "$RUN_DIR/install-serial.log" \
    -drive "file=$ISO,media=cdrom,if=none,format=raw,id=cdrom0${OMARCHY_ISO_THROTTLE_BPS:+,throttling.bps-read=$OMARCHY_ISO_THROTTLE_BPS}" \
    "${CDROM_DEVICE_ARGS[@]}" \
    -drive "file=$CIDATA_IMG,format=raw,if=none,id=cidata" \
    -device usb-storage,drive=cidata

  wait_for_unattended_install install "$RUN_DIR/install-serial.log" || return 1

  # Keep the installer's own clock, its log and the first boot's numbers next
  # to the base image while the system is reachable, so CI can report them
  # without attaching the disk (no nbd or loop device on a container runner).
  ssh_sudo "cat /var/log/omarchy-install-timing.json" >"$BASE_DIR/omarchy-install-timing.json" 2>/dev/null || true
  ssh_sudo "cat /var/log/omarchy-install.log" >"$BASE_DIR/omarchy-install.log" 2>/dev/null || true
  ssh_sudo "cat /etc/kernel/cmdline" >"$BASE_DIR/installed-cmdline.txt" 2>/dev/null || true
  # SSH can answer before startup finishes, and systemd-analyze refuses until
  # it has; wait (bounded) so the first-boot numbers are final.
  ssh_guest "timeout 120 systemctl is-system-running --wait >/dev/null; systemd-analyze" \
    >"$BASE_DIR/first-boot-systemd-analyze.txt" 2>/dev/null || true

  # This is the only first boot the harness ever sees, so it is where the
  # first-boot cost gets recorded: systemd's own timing, and whether the
  # ConditionNeedsUpdate= units ran.
  ssh_sudo "systemd-analyze; systemd-analyze blame | head -n 15" >"$BASE_DIR/first-boot-analyze.txt" 2>/dev/null || true
  ssh_sudo "systemctl show ldconfig.service systemd-hwdb-update.service systemd-journal-catalog-update.service systemd-sysusers.service -p Id -p ConditionResult" \
    >"$BASE_DIR/first-boot-update-units.txt" 2>/dev/null || true
  check_first_boot_update_units "$BASE_DIR/first-boot-update-units.txt" || return 1
  check_install_fast_path "$BASE_DIR/omarchy-install.log" "$BASE_DIR/omarchy-install-timing.json" || return 1

  # Everything the boot and the install read off the install medium, as QEMU
  # counted it at the ISO drive: the number a slow USB stick turns into time.
  # Read before the VM stops; nothing reads the ISO after the reboot.
  local medium_bytes
  medium_bytes=$(qmp '"query-blockstats"' |
    jq -rs '[.[] | .return? // empty | .[] | select(.device == "cdrom0" or .qdev == "cdrom0")
             | .stats.rd_bytes] | first // empty' 2>/dev/null)
  if [[ $medium_bytes =~ ^[0-9]+$ ]]; then
    echo "$medium_bytes" >"$BASE_DIR/medium-read-bytes.txt"
    log "Read $((medium_bytes >> 20)) MiB off the install medium during boot and install"
  fi

  log "Installed system is up. Saving base image."
  stop_vm
  mv "$BASE_DISK.building" "$BASE_DISK"
}
