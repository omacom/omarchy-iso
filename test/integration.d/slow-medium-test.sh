#!/bin/bash
#
# A medium too slow to read is named as such, with the disk untouched. The
# boot-time verify unit carries a size-based TimeoutStartSec so a stalling
# stick fails the pre-flight gate instead of hanging the install forever;
# this scenario forces that timeout and asserts the user reads "install
# medium is too slow" — not a generic failure. The regression it guards: a
# start timeout makes systemd STOP the unit, and on a dying medium the stop
# itself drags (SIGTERM cannot land on a read stuck in the driver), so the
# unit reports 'deactivating' long before 'failed'; the wait helper used to
# classify that window as "did not run".
#
# Mechanics: the ISO is booted unmodified. A systemd credential injected via
# SMBIOS type 11 adds a drop-in shrinking TimeoutStartSec — named 99-* so it
# sorts after the build-time 50-size-timeout.conf and wins the merge. The
# medium is throttled at boot so the hash cannot finish early, then choked
# over QMP once the installer is waiting at the gate: the hash is mid-read
# when the timeout's stop arrives, exactly like a dying stick.
#
# Boots the ISO itself, not the installed base image, so it needs no base.

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

VERIFY_UNIT=omarchy-root-image-verify.service
STATE=/run/omarchy-install/state.json

# Slow enough that hashing the multi-GB image cannot beat the timeout, fast
# enough that the live system boots promptly: the image needs 90+ s at this
# rate while the unit times out at 180 s only because the choke below stops
# the hash long before either.
BOOT_THROTTLE_BPS=$((40 * 1024 * 1024))

# From unit start (early boot): long enough that SSH is up and the choke has
# landed first, short enough to keep the scenario brisk.
TIMEOUT_DROPIN=$'[Service]\nTimeoutStartSec=180\n'

# ------------------------------------------------------------------ fixture

# QMP is line-delimited JSON: the whole command must be a single line, and
# qmp() swallows errors, so read the response — a failed choke would let the
# hash win the race against the timeout and pass the gate legitimately.
throttle_medium() {
  local bps="$1" resp
  resp=$(qmp "\"block_set_io_throttle\", \"arguments\": {\"device\": \"cdrom0\", \"bps\": $bps, \"bps_rd\": 0, \"bps_wr\": 0, \"iops\": 0, \"iops_rd\": 0, \"iops_wr\": 0}")
  if [[ $resp == *'"error"'* || $resp != *'"return"'* ]]; then
    echo "block_set_io_throttle failed: $resp" >&2
    return 1
  fi
}

# -------------------------------------------------------------------- phases

install_from_slow_medium() {
  local cred
  cred=$(base64 -w0 <<<"$TIMEOUT_DROPIN")

  [[ -f $SSH_KEY ]] || ssh-keygen -t ed25519 -N "" -q -C "omarchy-integration" -f "$SSH_KEY"
  detect_packages
  build_cidata

  qemu-img create -f qcow2 "$RUN_DIR/disk.qcow2" 40G >/dev/null
  if [[ $FIRMWARE == uefi ]]; then
    cp "$OVMF_VARS_TEMPLATE" "$RUN_DIR/OVMF_VARS.4m.fd"
    ACTIVE_OVMF="$RUN_DIR/OVMF_VARS.4m.fd"
  fi

  log "Autoinstalling from a throttled medium (headless)"
  start_vm "$RUN_DIR/disk.qcow2" "$RUN_DIR/serial.log" \
    -drive "file=$ISO,media=cdrom,if=none,format=raw,id=cdrom0,throttling.bps-total=$BOOT_THROTTLE_BPS" \
    -device ide-cd,drive=cdrom0,bootindex=2 \
    -drive "file=$CIDATA_IMG,format=raw,if=none,id=cidata" \
    -device usb-storage,drive=cidata \
    "${LIVE_CIDATA_SMBIOS[@]}" \
    -smbios "type=11,value=io.systemd.credential.binary:systemd.unit-dropin.${VERIFY_UNIT}~99-test-timeout=$cred"

  wait_for_live_root_ssh 300

  check "shrunk timeout is in effect" \
    ssh_live_root "systemctl show -p TimeoutStartUSec --value $VERIFY_UNIT | grep -qx 3min"

  # The choke must land while the installer is already waiting at the gate:
  # the field failure is a user parked on the pre-flight phase when the
  # timeout hits, with the helper actively polling the unit through systemd's
  # slow stop of it. Choking earlier stalls the installer's own climb to the
  # gate, and it then only samples the unit after the stop has settled —
  # which hides exactly the window this scenario exists to pin down.
  log "Waiting for the installer to reach the verify gate"
  local gated=0
  until ssh_live_root "jq -e '.current_phase == \"Preparing install target\"' $STATE" >/dev/null 2>&1; do
    if ! vm_running; then
      echo "VM exited before the installer reached the verify gate" >&2
      return 1
    fi
    if ((gated >= 300)); then
      capture_console "failure-gate-timeout"
      echo "Timed out waiting for the installer to reach the verify gate" >&2
      return 1
    fi
    sleep 2
    ((gated += 2))
  done

  # The package mirror is hashed first (its unit runs Before= the image's), so
  # the gate can be reached while the image's hash has not started yet. Choke
  # once it has: the timeout under test is the image unit's, counted from its
  # start; at the boot throttle the mirror takes ~35 s and the image 90+ s.
  local started=0
  until [[ $(ssh_live_root "systemctl show -p ActiveState --value $VERIFY_UNIT" 2>/dev/null) == activating ]]; do
    if ((started >= 120)); then
      echo "The image's verify unit never started hashing" >&2
      break
    fi
    sleep 1
    ((started += 1))
  done

  # If the hash already finished, the gate passes legitimately and nothing
  # below tests the timeout; the throttle above is sized to prevent this.
  check "verify unit is still hashing when the medium dies" \
    ssh_live_root "systemctl show -p ActiveState --value $VERIFY_UNIT | grep -qx activating"

  log "Choking the medium to 256 KB/s"
  # Slow enough that the multi-GB hash cannot finish within the 180 s timeout
  # (<45 MiB read) and stopping a mid-read readahead takes visible seconds, yet
  # fast enough that BFQ's normal-priority reads off airootfs.sfs (SSH polling,
  # dashboard, systemctl) cannot starve the IOSchedulingClass=idle hasher past
  # the 60 s stall watchdog or the guest kernel's 30 s command timeout — at
  # 64 KB/s, a few MiB of normal-priority page faults tripped "made no progress
  # for 60 s" before the 180 s start timeout fired.
  throttle_medium 262144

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

  # Lift the choke so the stuck read drains and the unit can settle into its
  # terminal state, and so the assertions below are not themselves throttled.
  throttle_medium 0
  local settled=0
  until ssh_live_root "systemctl show -p ActiveState --value $VERIFY_UNIT | grep -qx failed" 2>/dev/null; do
    if ((settled >= 120)); then
      break
    fi
    sleep 2
    ((settled += 2))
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

assert_named_slow() {
  check "verify unit ended in a start timeout" \
    ssh_live_root "systemctl show -p Result --value $VERIFY_UNIT | grep -qx timeout"
  check "install halted in the pre-flight phase" \
    ssh_live_root "jq -e '[.phases[] | select(.status == \"failed\") | .name] == [\"Preparing install target\"]' $STATE"
  check "the error names the slow medium" \
    ssh_live_root "jq -r '.phases[] | select(.status == \"failed\") | .error' $STATE | grep -q 'install medium is too slow: try another USB stick or port'"
  check "nothing ran after the pre-flight phase" \
    ssh_live_root "jq -e '[.phases[] | select(.status == \"ok\") | .name] == [\"Preparing live environment\"]' $STATE"
  check "target disk has no partition table" \
    ssh_live_root "! lsblk -rno TYPE /dev/vda | grep -qx part && ! blkid /dev/vda"
  # The stopped-banner renders red on dark, which OCR misreads; the log
  # carries the dashboard's own record of the stop.
  check "dashboard reported the installer stopped" \
    grep -q "installer child exited with status 1" "$RUN_DIR/omarchy-install.log"
  check "dashboard shows the slow-medium advice" \
    screen_shows "too slow"
}

# ---------------------------------------------------------------------- main

install_from_slow_medium
assert_named_slow
finish
