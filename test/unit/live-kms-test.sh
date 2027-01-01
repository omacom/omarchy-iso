#!/bin/bash
#
# x86_64 UEFI live boots stay on simpledrm (UEFI GOP) during installation so
# GPU KMS bugs and passive-adapter EDID failures cannot black-screen the TUI
# installer. Written into /new_root/etc/modprobe.d before switch_root in
# hooks/omarchy_try so systemd's read-only generator sandbox is never involved
# and Try Omarchy's soft-reboot drops it automatically. BIOS, headless UEFI,
# and aarch64 boots keep native KMS.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
HOOK="$ROOT/configs/airootfs/etc/initcpio/hooks/omarchy_try"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

run_early_and_late() {
  local arch=$1 efi=$2 fb=$3 initrd=$4 root_dir=$5 udev_rc=${6:-0}
  mkdir -p "$work/stub-bin"
  printf '#!/bin/sh\necho "udevadm $*" >>"%s/udev.log"\nexit %s\n' "$work" "$udev_rc" >"$work/stub-bin/udevadm"
  chmod +x "$work/stub-bin/udevadm"
  PATH="$work/stub-bin:$PATH" \
    OMARCHY_LIVE_KMS_ARCH="$arch" \
    OMARCHY_LIVE_KMS_EFI_DIR="$efi" \
    OMARCHY_LIVE_KMS_SIMPLEFB_DIR="$fb" \
    OMARCHY_LIVE_KMS_INITRD_ROOT="$initrd" \
    OMARCHY_LIVE_KMS_ROOT="$root_dir" \
    sh -c '. "$1"; boot_failed() { echo "boot_failed: $1" >&2; exit 42; }; udevd_running=1; run_earlyhook; run_latehook' _ "$HOOK"
}

# 1. x86_64 UEFI with simple-framebuffer writes the blacklist in run_earlyhook
#    (reloading udevadm before coldplug) and copies it into /new_root in run_latehook.
mkdir -p "$work/uefi/efi" "$work/uefi/simplefb/simple-framebuffer.0" "$work/uefi/initrd" "$work/uefi/root"
: >"$work/udev.log"
run_early_and_late x86_64 "$work/uefi/efi" "$work/uefi/simplefb" "$work/uefi/initrd" "$work/uefi/root"
initrd_conf="$work/uefi/initrd/etc/modprobe.d/omarchy-live-kms.conf"
conf="$work/uefi/root/etc/modprobe.d/omarchy-live-kms.conf"
[[ -f $initrd_conf ]] || fail "run_earlyhook did not write $initrd_conf"
[[ -f $conf ]] || fail "run_latehook did not copy $conf"
cmp -s "$initrd_conf" "$conf" || fail "initrd and /new_root blacklist files differ"
grep -qx "udevadm control --reload" "$work/udev.log" || fail "run_earlyhook did not reload udevadm"
for mod in amdgpu radeon i915 xe nouveau nova_core virtio_gpu bochs cirrus_qemu qxl vboxvideo vmwgfx ast mgag200 hyperv_drm; do
  grep -qx "blacklist $mod" "$conf" || fail "$conf missing 'blacklist $mod'"
  grep -qx "install $mod /bin/false" "$conf" || fail "$conf missing 'install $mod /bin/false'"
done

# 1b. A failed udevadm reload stops via boot_failed instead of masking the error.
mkdir -p "$work/reload-fail/initrd" "$work/reload-fail/root"
rc=0
run_early_and_late x86_64 "$work/uefi/efi" "$work/uefi/simplefb" "$work/reload-fail/initrd" "$work/reload-fail/root" 1 2>"$work/reload-fail.err" || rc=$?
(( rc == 42 )) && grep -q "could not reload udev" "$work/reload-fail.err" ||
  fail "failed udevadm reload did not call boot_failed (rc=$rc, err=$(cat "$work/reload-fail.err"))"

# 2. Legacy BIOS (no /sys/firmware/efi) writes nothing so native KMS stays active.
mkdir -p "$work/bios/simplefb/simple-framebuffer.0" "$work/bios/initrd" "$work/bios/root"
run_early_and_late x86_64 "$work/bios/no-efi" "$work/bios/simplefb" "$work/bios/initrd" "$work/bios/root"
[[ ! -e "$work/bios/initrd/etc/modprobe.d/omarchy-live-kms.conf" && ! -e "$work/bios/root/etc/modprobe.d/omarchy-live-kms.conf" ]] ||
  fail "BIOS boot wrote a KMS blacklist without /sys/firmware/efi"

# 3. UEFI without simple-framebuffer (e.g. headless) writes nothing.
mkdir -p "$work/headless/efi" "$work/headless/simplefb" "$work/headless/initrd" "$work/headless/root"
run_early_and_late x86_64 "$work/headless/efi" "$work/headless/simplefb" "$work/headless/initrd" "$work/headless/root"
[[ ! -e "$work/headless/initrd/etc/modprobe.d/omarchy-live-kms.conf" && ! -e "$work/headless/root/etc/modprobe.d/omarchy-live-kms.conf" ]] ||
  fail "headless UEFI boot wrote a KMS blacklist without simple-framebuffer"

# 4. aarch64 writes nothing so ARM boards keep their platform display drivers.
mkdir -p "$work/arm/efi" "$work/arm/simplefb/simple-framebuffer.0" "$work/arm/initrd" "$work/arm/root"
run_early_and_late aarch64 "$work/arm/efi" "$work/arm/simplefb" "$work/arm/initrd" "$work/arm/root"
[[ ! -e "$work/arm/initrd/etc/modprobe.d/omarchy-live-kms.conf" && ! -e "$work/arm/root/etc/modprobe.d/omarchy-live-kms.conf" ]] ||
  fail "aarch64 boot wrote a KMS blacklist"

# 5. The omarchy_try hook is enabled in the live initramfs config.
grep -qE '^HOOKS=.*omarchy_try' "$ROOT/configs/airootfs/etc/mkinitcpio.conf.d/archiso.conf" ||
  fail "archiso.conf no longer includes the omarchy_try hook"

echo "ok - hooks/omarchy_try keeps x86_64 UEFI live installs on simpledrm and leaves BIOS/headless/aarch64 untouched"
