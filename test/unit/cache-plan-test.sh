#!/bin/bash
# shellcheck disable=SC2015,SC2016 # ok || fail pairs; literal $ in patterns
#
# omarchy-cache-plan writes the plan both page-cache units follow: how much of
# the root image omarchy-root-image-verify keeps ("verify"), and what
# omarchy-cache-warm reads afterwards ("warm"). The plan file is the
# interface, so this runs the real script against sparse fixtures (sizes are
# apparent) and asserts the plan, then the unit that runs it.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
TOOL="$ROOT/configs/airootfs/usr/local/bin/omarchy-cache-plan"
UNIT="$ROOT/configs/airootfs/etc/systemd/system/omarchy-cache-plan.service"
UNITS="$ROOT/configs/airootfs/etc/systemd/system"
WANTED="$UNITS/multi-user.target.wants/omarchy-cache-plan.service"
GENERATOR="$ROOT/configs/airootfs/etc/systemd/system-generators/omarchy-luks-calibrate-order"

fails=0
fail() { echo "FAIL: $*"; fails=1; }
ok() { echo "ok: $*"; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
arch_dir="$work/medium/arch/$(uname -m)"
image="$arch_dir/omarchy-root.sfs"
mkdir -p "$arch_dir" "$work/mirror" "$work/orch"
echo "# orch" >"$work/orch/sample.py"

# kb PATH: a sparse file of that many KiB.
kb() { truncate -s "$1K" "$2"; }

# plan MEMAVAIL_KB|none: plans into $work/plan; rc, out and lines left behind.
plan() {
  rm -f "$work/plan"
  if [[ $1 == none ]]; then
    printf 'MemTotal:  4000000 kB\n' >"$work/meminfo"
  else
    printf 'MemTotal:  4000000 kB\nMemAvailable:  %s kB\n' "$1" >"$work/meminfo"
  fi
  rc=0
  out=$(OMARCHY_BOOTMNT="$work/medium" OMARCHY_OFFLINE_MIRROR="$work/mirror" \
    OMARCHY_MEMINFO="$work/meminfo" OMARCHY_ORCHESTRATOR_DIR="$work/orch" \
    OMARCHY_ARCHINSTALL_GLOB="$work/no-archinstall" \
    bash "$TOOL" "$work/plan" 2>&1) || rc=$?
  lines=$(grep -v '^#' "$work/plan" 2>/dev/null || true)
  # The medium's reads only: installer tools depend on the host.
  medium=$(grep "^warm [0-9]* $work/\(medium\|mirror\)/" <<<"$lines" || true)
}

# A 4 MiB image on a machine with room: keep all of it.
kb 4096 "$image"
plan 2000000
[[ $rc == 0 && $(head -n1 <<<"$lines") == "verify 4096 $image" ]] \
  && ok "an image that fits is kept whole" || fail "rc=$rc plan: $lines"

# 65% of 800 MiB is 520 MiB, 8 MiB above the 512 MiB reserve: keep the
# first 8 MiB of 16 (MemAvailable less 512 MiB would keep all 16).
kb 16384 "$image"
plan 819200
grep -qx "verify 8192 $image" <<<"$lines" && ok "the keep is 65% of MemAvailable less 512 MiB" \
  || fail "keep with 8 MiB to spare: $lines"
# Whole MiB: 1000 KiB more MemAvailable adds 650 KiB, still 8 MiB.
plan $((819200 + 1000))
grep -qx "verify 8192 $image" <<<"$lines" && ok "the keep is whole MiB" || fail "unaligned keep: $lines"
# 65% of 787 MiB is under the reserve.
plan 806000
grep -qx "verify 0 $image" <<<"$lines" && ok "no room keeps nothing" || fail "keep under the reserve: $lines"

# No MemAvailable: an empty plan, so the image stays cacheable as before.
plan none
[[ $rc == 0 && -f $work/plan && -z $lines ]] && ok "no MemAvailable: an empty plan" \
  || fail "rc=$rc without MemAvailable: $lines"

# The warm-up's budget, max(MemAvailable - 2 GiB, MemAvailable / 2), is
# charged the whole image; layers first, then the mirror largest first, each
# only if it still fits.
kb 200000 "$image"
kb 10000 "$arch_dir/omarchy-layer.intel-ptl-ipu7.tar.zst"
kb 60000 "$work/mirror/a-1-1-any.pkg.tar.zst"
kb 50000 "$work/mirror/b-1-1-any.pkg.tar.zst"
kb 30000 "$work/mirror/c-1-1-any.pkg.tar.zst"
plan 600000
expected="warm 10000 $arch_dir/omarchy-layer.intel-ptl-ipu7.tar.zst
warm 60000 $work/mirror/a-1-1-any.pkg.tar.zst
warm 30000 $work/mirror/c-1-1-any.pkg.tar.zst"
[[ $medium == "$expected" ]] && ok "layers, then the mirror largest first, within the budget less the image" \
  || fail "reads with a 300000K budget: $medium"
grep -qx "verify 0 $image" <<<"$lines" && ok "the image is verified, not warmed" || fail "keep: $lines"
! grep -q "^warm .*omarchy-root.sfs$" <<<"$lines" && ok "the plan never reads the root image" \
  || fail "the root image is planned as a read: $lines"
[[ $out == *"plan: verify keeps 0K of the 200000K root image; warm 100000K of the medium within a 300000K budget"* ]] \
  && ok "the plan logs its decision" || fail "summary: $out"
# Under 2 GiB available the installer tools are left cold.
! grep -q "^warm .*/sample.py$" <<<"$lines" && ok "no tools under 2 GiB" || fail "tools planned at 600000K: $lines"

# An image larger than the budget: nothing else off the medium, tools still.
kb 3962000 "$image"
plan 3670016
[[ -z $medium ]] && ok "an image over the budget leaves the medium unread" || fail "medium reads: $medium"
grep -qx "warm 1 $work/orch/sample.py" <<<"$lines" && ok "the installer tools are still warmed" \
  || fail "no tools at 3.5 GiB: $lines"
grep -q "^verify [0-9]* $image$" <<<"$lines" && ok "and the image still has a verify line" || fail "no verify line: $lines"

# Under the 256 MiB warm floor: still a verify line, no warm lines.
kb 200000 "$image"
plan 500000
[[ -z $medium ]] && grep -q "^verify " <<<"$lines" && ok "under the warm floor: keep only" \
  || fail "under the floor: $lines"

# Written whole or not at all: no temp file left beside it; usage without args.
[[ $(find "$work" -maxdepth 1 -name 'plan.*' | wc -l) == 0 ]] && ok "no temp file left" || fail "temp files left"
rc=0
bash "$TOOL" >/dev/null 2>&1 || rc=$?
[[ $rc == 2 ]] && ok "no plan path is a usage error" || fail "no-arg rc=$rc"

# The unit.
grep -qx 'ExecStart=/usr/local/bin/omarchy-cache-plan ${RUNTIME_DIRECTORY}/plan' "$UNIT" \
  && grep -qx 'RuntimeDirectory=omarchy-cache-plan' "$UNIT" \
  && ok "the unit plans into /run/omarchy-cache-plan/plan" || fail "unit ExecStart/RuntimeDirectory"
grep -qx 'Type=oneshot' "$UNIT" && grep -qx 'RemainAfterExit=yes' "$UNIT" \
  && ok "oneshot, and the plan stays while it is active" || fail "unit type"
grep -q '^Before=.*omarchy-root-image-verify\.service' "$UNIT" && grep -q '^Before=.*omarchy-cache-warm\.service' "$UNIT" \
  && ok "plans before the verify and the warm-up" || fail "unit is not ordered before its consumers"
grep -q '^After=.*omarchy-mirror-verify\.service' "$UNIT" && grep -q '^After=.*omarchy-greeter-ready\.service' "$UNIT" \
  && ok "plans after the mirror hash and the greeter" || fail "unit After="
grep -q '^Wants=omarchy-cache-plan\.service$' "$UNITS/omarchy-root-image-verify.service" \
  && ! grep -q '^Requires=.*omarchy-cache-plan' "$UNITS/omarchy-root-image-verify.service" \
  && ok "the verify only wants the plan, so a failed plan never skips the hash" || fail "verify dependency on the plan"
grep -q '^Requires=omarchy-cache-plan\.service$' "$UNITS/omarchy-cache-warm.service" \
  && grep -q '^After=omarchy-cache-plan\.service$' "$UNITS/omarchy-cache-warm.service" \
  && ok "the warm-up requires the plan" || fail "warm-up dependency on the plan"
[[ -L $WANTED && $(readlink "$WANTED") == ../omarchy-cache-plan.service ]] && ok "enabled in multi-user.target" \
  || fail "not in multi-user.target.wants"
grep -q '^Before=omarchy-cache-plan\.service$' "$GENERATOR" && ok "serialized after LUKS calibration where calibration goes first" \
  || fail "omarchy-luks-calibrate-order does not order calibration before the plan"
grep -Fq '["/usr/local/bin/omarchy-cache-plan"]="0:0:755"' "$ROOT/configs/profiledef.sh" \
  && ok "profiledef makes it executable" || fail "profiledef.sh has no mode for omarchy-cache-plan"

exit "$fails"
