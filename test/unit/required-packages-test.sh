#!/bin/bash
#
# An x86_64 build whose repositories do not offer every T2 Mac package must
# stop, not warn and ship an image without them.

set -uo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
source "$ROOT/builder/required-packages.sh"
failures=0

check() {
  local label="$1" expected="$2" actual="$3"
  if [[ $expected == "$actual" ]]; then
    printf '  ok   %s\n' "$label"
  else
    printf '  FAIL %s: expected [%s], got [%s]\n' "$label" "$expected" "$actual"
    failures=$((failures + 1))
  fi
}

all=$(printf '%s\n' git linux-omarchy linux-t2 linux-t2-headers apple-t2-audio-config apple-bcm-firmware-fetcher t2fanrd)
check "x86_64 with every T2 package: nothing missing" "" "$(missing_required_packages x86_64 <<<"$all")"
check "x86_64 without t2fanrd: t2fanrd missing" "t2fanrd" "$(missing_required_packages x86_64 <<<"$(grep -vx t2fanrd <<<"$all")")"
check "x86_64 with only a prefix of a name: still missing" "linux-t2" \
  "$(missing_required_packages x86_64 <<<"$(grep -vx linux-t2 <<<"$all"; echo linux-t2-docs)")"
check "aarch64 without a kernel arg needs none of the T2 set" "" "$(missing_required_packages aarch64 <<<"git")"
plain_arm=$(printf '%s\n' git linux-omarchy linux-omarchy-headers)
check "plain aarch64 with its kernel and headers does not require vulkan-panfrost" "" \
  "$(missing_required_packages aarch64 linux-omarchy <<<"$plain_arm")"
cix=$(printf '%s\n' git linux-omarchy-cix linux-omarchy-cix-headers vulkan-panfrost)
check "aarch64 CIX with kernel, headers, and vulkan-panfrost: nothing missing" "" \
  "$(missing_required_packages aarch64 linux-omarchy-cix <<<"$cix")"
check "aarch64 CIX without kernel, headers, or vulkan-panfrost: all three missing" \
  $'linux-omarchy-cix\nlinux-omarchy-cix-headers\nvulkan-panfrost' \
  "$(missing_required_packages aarch64 linux-omarchy-cix <<<"git")"
check "aarch64 CIX missing only vulkan-panfrost: vulkan-panfrost missing" "vulkan-panfrost" \
  "$(missing_required_packages aarch64 linux-omarchy-cix <<<"$(grep -vx vulkan-panfrost <<<"$cix")")"
check "aarch64 CIX missing only kernel headers: headers missing" "linux-omarchy-cix-headers" \
  "$(missing_required_packages aarch64 linux-omarchy-cix <<<"$(grep -vx linux-omarchy-cix-headers <<<"$cix")")"

grep -Fq 'source /builder/required-packages.sh' "$ROOT/builder/build-iso.sh" ||
  check "build-iso.sh sources the check" "sourced" "not sourced"
# shellcheck disable=SC2016 # the literal call in build-iso.sh
grep -Fq 'missing_required_packages "$OMARCHY_ARCH" "$OMARCHY_KERNEL"' "$ROOT/builder/build-iso.sh" ||
  check "build-iso.sh runs the check" "runs" "does not run"
# shellcheck disable=SC2016 # verify both early repo offer check and final shipped mirror check
(( $(grep -Fc 'missing_required_packages "$OMARCHY_ARCH" "$OMARCHY_KERNEL"' "$ROOT/builder/build-iso.sh") >= 2 )) ||
  check "build-iso.sh checks both offered repos and final shipped mirror" "2+" "fewer than 2"

(( failures == 0 )) || exit 1
