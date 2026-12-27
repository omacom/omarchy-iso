#!/bin/bash
#
# A corrupt install medium is refused before the disk is touched. The root
# image ships on the ISO with its BLAKE3 digest beside it; omarchy-root-image-verify
# checks it at boot and the installer's pre-flight phase takes that verdict.
# Flip one byte inside the root image on a copy of the ISO (a badly
# flashed stick's damage, for real), autoinstall from it, and assert: the
# unit fails, the install halts in "Preparing install target" telling the
# user to re-flash, nothing after that phase ran, and the target disk, which
# holds a filesystem, is unchanged. Damaging the artifact rather than the recorded
# digest proves the digest is sensitive to the shipped bytes at that
# offset; the fixture separately proves the pristine image matches its
# recorded digest host-side, so a build hashing the wrong or a stale file
# fails even in --reuse-base and standalone runs, where no install ever
# boots the untouched ISO. (That the verify truly reads the whole multi-GB
# image is the slow-medium scenario's business, where the read is what is
# being timed.)
#
# Boots the ISO itself, not the installed base image, so it needs no base.

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

# The 7 GB copy can live somewhere other than the run directory: a CI host
# that keeps run directories on a tmpfs sized for base images and overlays
# points OMARCHY_INTEGRATION_SCRATCH_DIR at its disk (the copy is read once
# at boot and once by the hasher, so a ramdisk buys it nothing).
CORRUPT_ISO="${OMARCHY_INTEGRATION_SCRATCH_DIR:-$BASE_DIR}/corrupt.iso"
# The root image's file name, resolved from the ISO instead of assumed: with
# a wrong hardcoded name this scenario would silently test nothing.
IMAGE_PATH=$(xorriso -indev "$ISO" -find /arch/x86_64 \( -name 'omarchy-root.sfs' -o -name 'omarchy-root.*.zst' \) 2>/dev/null |
  tr -d "'" | sed 's|^/||' | head -n1)
IMAGE_PATH=${IMAGE_PATH:-arch/x86_64/omarchy-root.sfs}
VERIFY_UNIT=omarchy-root-image-verify.service
STATE=/run/omarchy-install/state.json

# ------------------------------------------------------------------ fixture

# A copy of the ISO with one byte flipped inside the root image
# itself. ISO9660 files are contiguous extents with no per-file integrity
# data, so patching in place leaves everything else on the medium intact
# (cp --reflink makes the copy free on btrfs).
#
# The image's extent comes from the ISO9660 directory records themselves:
# xorriso reports the file's start LBA and byte size, so the flip is placed
# by filesystem metadata, not by searching for content (the zstd frame
# magic opens every mirror package and countless squashfs blocks on this
# ISO, so a content search would need fingerprinting games). ISO9660 files
# are single contiguous extents, which is what makes lba*2048 + offset a
# byte address inside this file and no other.
corrupt_iso() {
  local lba size start off orig flipped

  log "Copying the ISO and corrupting one byte inside the root image"
  mkdir -p "$(dirname "$CORRUPT_ISO")"
  rm -f "$CORRUPT_ISO"
  cp --reflink=auto "$ISO" "$CORRUPT_ISO"

  # "File data lba:  xt , startlba , blocks , filesize , path"
  # || true: under set -e a read off an empty pipe would kill the scenario
  # before the guard below could say what went wrong.
  read -r lba size < <(xorriso -indev "$ISO" -find "/$IMAGE_PATH" -exec report_lba 2>/dev/null |
    awk -F, '/File data lba/ { gsub(/ /, ""); print $2, $4 }') || true
  [[ ${lba:-} =~ ^[0-9]+$ && ${size:-} =~ ^[0-9]+$ ]] ||
    { echo "xorriso could not report the extent of $IMAGE_PATH" >&2; return 1; }
  start=$((lba * 2048))

  # Before damaging anything, prove the pristine artifact verifies: the
  # digest recorded at build time must match the bytes that ship, computed
  # here over the extent just located. Every booted install checks this
  # implicitly, but --reuse-base skips the install and this scenario runs
  # standalone, and in those modes nothing else would catch a build that
  # hashed the wrong or a stale file.
  local recorded computed hasher=b3sum
  if xorriso -osirrox on -indev "$ISO" -extract "/$IMAGE_PATH.b3" "$BASE_DIR/image.b3" >/dev/null 2>&1; then
    command -v b3sum >/dev/null ||
      { echo "b3sum is required on the host to verify $IMAGE_PATH.b3" >&2; return 1; }
    recorded=$(awk '{print $1; exit}' "$BASE_DIR/image.b3") || true
  elif xorriso -osirrox on -indev "$ISO" -extract "/$IMAGE_PATH.sha256" "$BASE_DIR/image.sha256" >/dev/null 2>&1; then
    hasher=sha256sum
    recorded=$(awk '{print $1; exit}' "$BASE_DIR/image.sha256") || true
  fi
  [[ ${recorded:-} =~ ^[0-9a-f]{64}$ ]] ||
    { echo "could not read the recorded digest for $IMAGE_PATH" >&2; return 1; }
  computed=$(dd if="$ISO" bs=1M iflag=skip_bytes,count_bytes skip="$start" count="$size" status=none | "$hasher" | cut -d' ' -f1)
  [[ $computed == "$recorded" ]] ||
    { echo "pristine image does not match its recorded digest (recorded ${recorded:0:8}..., shipped ${computed:0:8}...)" >&2; return 1; }
  log "Pristine image matches its recorded digest (${recorded:0:8}...)"

  # Deep enough to model bit-rot in the payload, and provably inside the
  # file's extent; +1 mod 256 so the byte always changes.
  off=$((start + 1048576))
  ((1048576 < size)) || { echo "image unexpectedly small: $size bytes" >&2; return 1; }
  orig=$(dd if="$CORRUPT_ISO" bs=1 skip="$off" count=1 status=none | od -An -tu1 | tr -d ' ')
  flipped=$(( (orig + 1) % 256 ))
  printf "\\$(printf '%03o' "$flipped")" |
    dd of="$CORRUPT_ISO" bs=1 seek="$off" conv=notrunc status=none
  log "Stream extent at LBA $lba ($size bytes); byte at ISO offset $off flipped ($orig -> $flipped)"
}

# -------------------------------------------------------------------- phases

install_from_corrupt_medium() {
  [[ -f $SSH_KEY ]] || ssh-keygen -t ed25519 -N "" -q -C "omarchy-integration" -f "$SSH_KEY"
  detect_packages
  build_cidata

  # A blank disk hides an early wipefs. Give the target a real filesystem
  # signature and retain a byte-for-byte reference outside the VM.
  truncate -s 32M "$RUN_DIR/existing.raw"
  mkfs.vfat -n KEEP_DATA "$RUN_DIR/existing.raw" >/dev/null
  qemu-img convert -f raw -O qcow2 "$RUN_DIR/existing.raw" "$RUN_DIR/pristine.qcow2"
  qemu-img resize -q "$RUN_DIR/pristine.qcow2" 40G
  qemu-img create -q -f qcow2 -F qcow2 -b "$RUN_DIR/pristine.qcow2" "$RUN_DIR/disk.qcow2"
  if [[ $FIRMWARE == uefi ]]; then
    cp "$OVMF_VARS_TEMPLATE" "$RUN_DIR/OVMF_VARS.4m.fd"
    ACTIVE_OVMF="$RUN_DIR/OVMF_VARS.4m.fd"
  fi

  # Boot the medium ahead of the populated target, including on BIOS.
  log "Autoinstalling from the corrupt medium (headless)"
  start_vm "$RUN_DIR/disk.qcow2" "$RUN_DIR/serial.log" \
    -drive "file=$CORRUPT_ISO,media=cdrom,if=none,format=raw,id=cdrom0" \
    -device ide-cd,drive=cdrom0,bootindex=0 \
    -drive "file=$CIDATA_IMG,format=raw,if=none,id=cidata" \
    -device usb-storage,drive=cidata \
    "${LIVE_CIDATA_SMBIOS[@]}"

  wait_for_live_root_ssh 120

  log "Waiting for the installer to stop"
  local waited=0
  until ssh_live_root 'grep -q "installer child exited" /var/log/omarchy-install.log' 2>/dev/null; do
    if ! vm_running; then
      echo "VM exited while waiting for the installer" >&2
      return 1
    fi
    if ((waited >= 600)); then
      capture_console "failure-installer-timeout"
      echo "Timed out waiting for the installer to stop" >&2
      return 1
    fi
    sleep 5
    ((waited += 5))
  done
  sleep 2
  capture_console "success-installer-stopped"
  ssh_live_root "cat /var/log/omarchy-install.log" >"$RUN_DIR/omarchy-install.log" 2>/dev/null || true
  ssh_live_root "cat $STATE" >"$RUN_DIR/state.json" 2>/dev/null || true
  ssh_live_root "journalctl -b -u $VERIFY_UNIT -o short-precise --no-pager" >"$RUN_DIR/verify-unit.journal" 2>/dev/null || true
}

# A dashboard assertion reads a live screen, so give the screen a few seconds
# to be readable instead of judging one frame: a console that blanked after
# ten idle minutes needs the unblank in ocr_screen to land, a repaint can be
# caught half-done, and OCR of a single frame is not perfectly repeatable.
# The pattern is an extended regex so a word broken by a hyphen can be
# matched loosely.
screen_shows() {
  local pattern="$1" deadline=$((SECONDS + 20))

  until grep -qiE "$pattern" <<<"$(ocr_screen)"; do
    ((SECONDS >= deadline)) && return 1
    sleep 2
  done
}

assert_refused() {
  check "verify unit failed on the corrupt image" \
    ssh_live_root "systemctl show -p Result --value $VERIFY_UNIT | grep -qx exit-code"
  check "install halted in the pre-flight phase" \
    ssh_live_root "jq -e '[.phases[] | select(.status == \"failed\") | .name] == [\"Preparing install target\"]' $STATE"
  check "the error tells the user to re-flash the medium" \
    ssh_live_root "jq -r '.phases[] | select(.status == \"failed\") | .error' $STATE | grep -q 'install medium is corrupt: re-flash it'"
  check "the error carries b3sum's verdict" \
    ssh_live_root "jq -r '.phases[] | select(.status == \"failed\") | .error' $STATE | grep -q 'did NOT match'"
  check "nothing ran after the pre-flight phase" \
    ssh_live_root "jq -e '[.phases[] | select(.status == \"ok\") | .name] == [\"Preparing live environment\"]' $STATE"
  check "target filesystem label is still readable" \
    ssh_live_root 'test "$(blkid -p -s LABEL -o value /dev/vda)" = KEEP_DATA'
  check "dashboard shows the installation stopped" \
    screen_shows "installation stopped"
  check "dashboard shows the re-flash advice" \
    screen_shows "re.?flash"
}

# ---------------------------------------------------------------------- main

# The ISO copy is a full 7 GB wherever cp cannot reflink (a tmpfs run
# directory, ext4); it is only needed while this scenario runs. Chain the
# harness's own exit handler: replacing it would leave the VM running and
# its SSH port taken for every scenario after this one.
corrupt_cleanup() {
  rm -f "$CORRUPT_ISO"
  cleanup
}
trap corrupt_cleanup EXIT
corrupt_iso
install_from_corrupt_medium
assert_refused
stop_vm
check "corrupt media left every target sector unchanged" qemu-img compare -q "$RUN_DIR/pristine.qcow2" "$RUN_DIR/disk.qcow2"
rm -f "$CORRUPT_ISO"
finish
