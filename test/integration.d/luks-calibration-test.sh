#!/bin/bash
# Exercise the shipped service, both format callers, missing/malformed-state
# fallbacks, actual keyslot costs and repeated unlocks in an 8 GiB live guest,
# a 4 GiB one, and a slow 8 GiB one without AES instructions.
# Standalone: OMARCHY_INTEGRATION_ISO=/path/to.iso bash test/integration.d/luks-calibration-test.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

[[ -f $SSH_KEY ]] || ssh-keygen -t ed25519 -N "" -q -C "omarchy-integration" -f "$SSH_KEY"
qemu-img create -f qcow2 "$RUN_DIR/scratch.qcow2" 1G >/dev/null
cp "$OVMF_VARS_TEMPLATE" "$RUN_DIR/OVMF_VARS.4m.fd"
ACTIVE_OVMF="$RUN_DIR/OVMF_VARS.4m.fd"
MEMORY=8192 start_vm "$RUN_DIR/scratch.qcow2" "$RUN_DIR/serial.log" \
  -drive "file=$ISO,media=cdrom,if=none,format=raw,id=cdrom0" \
  -device ide-cd,drive=cdrom0,bootindex=2
bootstrap_live_root_ssh
# No cidata is attached: the wizard waits while the guest test waits for the
# service to exit successfully. A deliberate skip exercises normal formatting.
ssh_live_root 'cat >/tmp/luks-calibration-guest.py' <"$ROOT/test/luks-calibration-guest.py"
if ssh_live_root 'python /tmp/luks-calibration-guest.py' >"$RUN_DIR/calibration.json" 2>"$RUN_DIR/calibration.stderr"; then
  check "both callers format and unlock after completed or skipped calibration" true
else
  cat "$RUN_DIR/calibration.stderr" >&2
  check "both callers format and unlock after completed or skipped calibration" false
fi
ssh_live_root 'journalctl -b -u omarchy-luks-calibrate.service --no-pager' >"$RUN_DIR/calibration-unit.log"
stop_vm

# A nominal 4 GiB VM has <4 GiB usable RAM. cryptsetup's memory cap here
# depends on free RAM at the instant it starts. This must take the fallback.
cp "$OVMF_VARS_TEMPLATE" "$RUN_DIR/OVMF_VARS.4m.fd"
MEMORY=4096 start_vm "$RUN_DIR/scratch.qcow2" "$RUN_DIR/small-memory-serial.log" \
  -drive "file=$ISO,media=cdrom,if=none,format=raw,id=cdrom0" \
  -device ide-cd,drive=cdrom0,bootindex=2
bootstrap_live_root_ssh
ssh_live_root 'cat >/tmp/luks-calibration-guest.py' <"$ROOT/test/luks-calibration-guest.py"
if ssh_live_root 'python /tmp/luks-calibration-guest.py --expect-no-cache' >"$RUN_DIR/small-memory.json" 2>"$RUN_DIR/small-memory.stderr"; then
  check "4 GiB live guest formats and unlocks with normal calibration" true
else
  cat "$RUN_DIR/small-memory.stderr" >&2
  check "4 GiB live guest formats and unlocks with normal calibration" false
fi
ssh_live_root 'journalctl -b -u omarchy-luks-calibrate.service --no-pager' >"$RUN_DIR/small-memory-unit.log"
stop_vm

# A slow CPU without AES instructions, like a Core 2 Duo: 4 Argon2id passes
# over 1 GiB outlast 2 s, so cryptsetup keeps 4 iterations at less memory.
# A CPU quota on the calibration unit and on the formats stands in for the
# slow CPU; both see the same one. That cost must be cached and reused.
cp "$OVMF_VARS_TEMPLATE" "$RUN_DIR/OVMF_VARS.4m.fd"
MEMORY=8192 CPU_FLAGS=-aes start_vm "$RUN_DIR/scratch.qcow2" "$RUN_DIR/slow-cpu-serial.log" \
  -drive "file=$ISO,media=cdrom,if=none,format=raw,id=cdrom0" \
  -device ide-cd,drive=cdrom0,bootindex=2
bootstrap_live_root_ssh
ssh_live_root 'cat >/tmp/luks-calibration-guest.py' <"$ROOT/test/luks-calibration-guest.py"
ssh_live_root 'systemctl set-property --runtime omarchy-luks-calibrate.service CPUQuota=40% && systemctl restart omarchy-luks-calibrate.service'
if ssh_live_root 'systemd-run --scope --quiet -p CPUQuota=40% python /tmp/luks-calibration-guest.py --expect-slow-cpu' >"$RUN_DIR/slow-cpu.json" 2>"$RUN_DIR/slow-cpu.stderr"; then
  check "slow CPU caches its reduced-memory cost and formats Adiantum with it" true
else
  cat "$RUN_DIR/slow-cpu.stderr" >&2
  check "slow CPU caches its reduced-memory cost and formats Adiantum with it" false
fi
ssh_live_root 'journalctl -b -u omarchy-luks-calibrate.service --no-pager' >"$RUN_DIR/slow-cpu-unit.log"
stop_vm
finish
