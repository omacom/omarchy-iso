#!/bin/bash
#
# The nightly's decisions, tried without a runner: which channels a run makes
# and where they go (test/vm-image/nightly-plan), what it lays out and what
# latest.json then says (test/vm-image/nightly-layout), how it checks what the
# CDN serves (test/vm-image/nightly-check-cdn), and two things the install test
# decides from what it is given: which Omarchy packages an ISO installs, and
# when an install is over.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
plan="$ROOT/test/vm-image/nightly-plan"
layout="$ROOT/test/vm-image/nightly-layout"
harness="$ROOT/test/integration.d/base-test.sh"
bash -n "$plan"
bash -n "$layout"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
equal() { [[ $2 == "$3" ]] || fail "$1: got '$2', expected '$3'"; }
refused() { # description, command...: it has to fail and say why
  local what=$1; shift
  if "$@" >"$tmp/refused.out" 2>"$tmp/refused.err"; then fail "$what was accepted"; fi
  [[ -s $tmp/refused.err ]] || fail "$what was refused without a word"
}

# ---------------------------------------------------------------- nightly-plan
planned() { "$plan" "$@" 2>/dev/null; }

first=$(planned 2026.10.09 431 1 schedule v4.0.4 "")
equal "a first run makes every lane" "$(jq -r 'map(.channel) | join(",")' <<<"$first")" "edge,edge-aarch64,edge-snapdragon,cloud-edge,cloud-edge-aarch64,cloud-rc,cloud-rc-aarch64,cloud-stable,cloud-stable-aarch64,stable"
lane() { jq -r --arg c "$1" ".[] | select(.channel == \$c) | $2" <<<"$3"; }
equal "each lane says its architecture" "$(jq -r 'map(.arch) | join(",")' <<<"$first")" "x86_64,aarch64,aarch64,x86_64,aarch64,x86_64,aarch64,x86_64,aarch64,x86_64"
equal "the cloud-edge lane has the edge version" "$(lane cloud-edge .version "$first")" "2026.10.09.431"
equal "the cloud-edge path" "$(lane cloud-edge .release "$first")" "cloud-edge/2026.10.09.431"
equal "the cloud-edge-aarch64 lane has the edge version" "$(lane cloud-edge-aarch64 .version "$first")" "2026.10.09.431"
equal "the cloud-edge-aarch64 path" "$(lane cloud-edge-aarch64 .release "$first")" "cloud-edge-aarch64/2026.10.09.431"
equal "the cloud-rc lane has a distinct rc version" "$(lane cloud-rc .version "$first")" "2026.10.09.431-rc"
equal "the cloud-rc path" "$(lane cloud-rc .release "$first")" "cloud-rc/2026.10.09.431-rc"
equal "the cloud-stable lane has the release version" "$(lane cloud-stable .version "$first")" "4.0.4"
equal "the cloud-stable path has the run number" "$(lane cloud-stable .release "$first")" "cloud-stable/4.0.4/431"
equal "the cloud-stable-aarch64 path has the run number" "$(lane cloud-stable-aarch64 .release "$first")" "cloud-stable-aarch64/4.0.4/431"
equal "the aarch64 lane has the edge version" "$(lane edge-aarch64 .version "$first")" "2026.10.09.431"
equal "the aarch64 path" "$(lane edge-aarch64 .release "$first")" "edge-aarch64/2026.10.09.431"
equal "the Snapdragon lane has the edge version" "$(lane edge-snapdragon .version "$first")" "2026.10.09.431"
equal "the Snapdragon path" "$(lane edge-snapdragon .release "$first")" "edge-snapdragon/2026.10.09.431"
equal "the edge version" "$(jq -r '.[0].version' <<<"$first")" "2026.10.09.431"
equal "the edge path" "$(jq -r '.[0].release' <<<"$first")" "edge/2026.10.09.431"
equal "the stable version is the release's" "$(lane stable .version "$first")" "4.0.4"
equal "the stable path has the run number" "$(lane stable .release "$first")" "stable/4.0.4/431"

again=$(planned 2026.10.09 431 2 schedule v4.0.4 "")
equal "a run started again has its own edge version" "$(jq -r '.[0].version' <<<"$again")" "2026.10.09.431.2"
equal "a run started again has its own stable path" "$(lane stable .release "$again")" "stable/4.0.4/431.2"
[[ $(jq -r '.[].release' <<<"$first" | sort) != "$(jq -r '.[].release' <<<"$again" | sort)" ]] ||
  fail "two attempts of one run share a path"

equal "a published release is left out of a scheduled run" \
  "$(planned 2026.10.09 432 1 schedule v4.0.4 4.0.4 | jq -r 'map(.channel) | join(",")')" "edge,edge-aarch64,edge-snapdragon,cloud-edge,cloud-edge-aarch64,cloud-rc,cloud-rc-aarch64"
equal "a new release is made on the next scheduled run" \
  "$(lane stable .version "$(planned 2026.10.09 432 1 schedule v4.0.5 4.0.4)")" "4.0.5"
equal "a manual run makes a published release again" \
  "$(planned 2026.10.09 432 1 workflow_dispatch v4.0.4 4.0.4 | jq -r 'map(.channel) | join(",")')" "edge,edge-aarch64,edge-snapdragon,cloud-edge,cloud-edge-aarch64,cloud-rc,cloud-rc-aarch64,cloud-stable,cloud-stable-aarch64,stable"

# Hourly --cloud-only refresh skips unchanged channels and builds only channels whose package version moved.
same_state='{"cloud-edge":{"repo":"4.0.0.r2-1","published":"4.0.0.r2-1"},"cloud-edge-aarch64":{"repo":"4.0.0.r2-1","published":"4.0.0.r2-1"},"cloud-rc":{"repo":"4.0.4-1","published":"4.0.4-1"},"cloud-rc-aarch64":{"repo":"4.0.4-1","published":"4.0.4-1"},"cloud-stable":{"repo":"4.0.4-1","published":"4.0.4-1"},"cloud-stable-aarch64":{"repo":"4.0.4-1","published":"4.0.4-1"}}'
equal "hourly cloud refresh with no changes plans zero lanes" \
  "$(planned --cloud-only --cloud-state "$same_state" 2026.10.09 433 1 schedule v4.0.4 4.0.4 | jq -r 'length')" "0"
changed_state='{"cloud-edge":{"repo":"4.0.0.r3-1","published":"4.0.0.r2-1"},"cloud-edge-aarch64":{"repo":"4.0.0.r3-1","published":"4.0.0.r2-1"},"cloud-rc":{"repo":"4.0.5rc1-1","published":"4.0.4-1"},"cloud-rc-aarch64":{"repo":"4.0.4-1","published":"4.0.4-1"},"cloud-stable":{"repo":"4.0.4-1","published":"4.0.4-1"},"cloud-stable-aarch64":{"repo":"4.0.4-1","published":"4.0.4-1"}}'
equal "hourly cloud refresh builds only changed cloud channels" \
  "$(planned --cloud-only --cloud-state "$changed_state" 2026.10.09 433 1 schedule v4.0.4 4.0.4 | jq -r 'map(.channel) | join(",")')" "cloud-edge,cloud-edge-aarch64,cloud-rc"
equal "manual --cloud-only builds all six cloud channels even when unchanged" \
  "$(planned --cloud-only --cloud-state "$same_state" 2026.10.09 433 1 workflow_dispatch v4.0.4 4.0.4 | jq -r 'map(.channel) | join(",")')" "cloud-edge,cloud-edge-aarch64,cloud-rc,cloud-rc-aarch64,cloud-stable,cloud-stable-aarch64"
equal "daily run with unchanged cloud-state still refreshes cloud-edge and skips up-to-date rc/stable" \
  "$(planned --cloud-state "$same_state" 2026.10.09 433 1 schedule v4.0.4 4.0.4 | jq -r 'map(.channel) | join(",")')" "edge,edge-aarch64,edge-snapdragon,cloud-edge,cloud-edge-aarch64"

# When stable packages promote ahead of the GitHub release tag, cloud-stable uses the repo package version.
promoted_state='{"cloud-edge":{"repo":"4.0.0.r2-1","published":"4.0.0.r2-1"},"cloud-edge-aarch64":{"repo":"4.0.0.r2-1","published":"4.0.0.r2-1"},"cloud-rc":{"repo":"4.0.4-1","published":"4.0.4-1"},"cloud-rc-aarch64":{"repo":"4.0.4-1","published":"4.0.4-1"},"cloud-stable":{"repo":"4.0.5-1","published":"4.0.4-1"},"cloud-stable-aarch64":{"repo":"4.0.5-1","published":"4.0.4-1"}}'
promoted=$(planned --cloud-only --cloud-state "$promoted_state" 2026.10.09 434 1 schedule v4.0.4 4.0.4)
equal "cloud-stable version follows the promoted repo package version" "$(lane cloud-stable .version "$promoted")" "4.0.5"
equal "cloud-stable path uses the promoted repo version" "$(lane cloud-stable .release "$promoted")" "cloud-stable/4.0.5/434"

# Missing repo versions in --cloud-state must fail loudly rather than silently skip.
missing_state='{"cloud-edge":{"repo":"","published":"4.0.0.r2-1"}}'
refused "a cloud-state entry with an empty repo version" "$plan" --cloud-only --cloud-state "$missing_state" 2026.10.09 434 1 schedule v4.0.4 4.0.4

refused "a release tag that is not a version" "$plan" 2026.10.09 431 1 schedule nightly ""
refused "an empty release tag" "$plan" 2026.10.09 431 1 schedule "" ""
refused "a release tag with a path in it" "$plan" 2026.10.09 431 1 schedule "v4.0.4/../x" ""
refused "a run number that is not a number" "$plan" 2026.10.09 "" 1 schedule v4.0.4 ""
refused "a date in another form" "$plan" 2026-10-09 431 1 schedule v4.0.4 ""

# -------------------------------------------------------------- nightly-layout
sealed() { # directory: what vm-seal leaves
  rm -rf "$1"; mkdir -p "$1"
  local file
  for file in base.qcow2 vmlinuz initrd cmdline; do echo "$file of ${1##*/}" >"$1/$file"; done
  echo "sums of the seal" >"$1/SHA256SUMS"
}
export SITE=https://nightly.example ISO_SITE=https://iso.example ISO_COMMIT=0123456789abcdef0123456789abcdef01234567

# Edge. pacman answers for omarchy and omarchy-dev with the one installed
# package, so its line is there twice.
mkdir -p "$tmp/release"
echo "an edge iso" >"$tmp/release/omarchy-2026.10.09-x86_64-edge.iso"
sealed "$tmp/sealed-edge"
printf '%s\n' "omarchy-dev 4.0.0.r6818.gc352b62-2" "omarchy-dev 4.0.0.r6818.gc352b62-2" \
  "/usr/lib/modules/7.2.8-5-omarchy-bore/pkgbase is owned by linux-omarchy-bore 7.2.8-5" "7.2.8-5-omarchy-bore" >"$tmp/edge-packages"
"$layout" edge 2026.10.09.431 edge/2026.10.09.431 "$tmp/release/omarchy-2026.10.09-x86_64-edge.iso" \
  "$tmp/sealed-edge" "$tmp/edge-packages" "$tmp/out" >/dev/null
json=$tmp/out/edge/latest.json
dir=$tmp/out/edge/2026.10.09.431
field() { jq -r "$1" "$json"; }

equal "edge: files published" "$(cd "$tmp/out" && find . -type f | LC_ALL=C sort | paste -sd' ')" \
  "./edge/2026.10.09.431/omarchy-edge-2026.10.09.431.iso ./edge/2026.10.09.431/omarchy-edge-2026.10.09.431.iso.sha256 ./edge/2026.10.09.431/omarchy-edge-2026.10.09.431.qcow2 ./edge/2026.10.09.431/omarchy-edge-2026.10.09.431.qcow2.sha256 ./edge/2026.10.09.431/unpacked/SHA256SUMS ./edge/2026.10.09.431/unpacked/cmdline ./edge/2026.10.09.431/unpacked/initrd ./edge/2026.10.09.431/unpacked/vm-boot ./edge/2026.10.09.431/unpacked/vmlinuz ./edge/latest.json"
(cd "$dir" && sha256sum -c --quiet ./*.sha256) || fail "edge: a checksum file does not match the file it is for"
equal "edge: the ISO and the image each have a checksum file" "$(cd "$dir" && ls ./*.sha256 | wc -l)" "2"
equal "edge: the image is the sealed disk" "$(cat "$dir/omarchy-edge-2026.10.09.431.qcow2")" "base.qcow2 of sealed-edge"
(cd "$dir/unpacked" && sha256sum -c --quiet SHA256SUMS) || fail "edge: SHA256SUMS does not match the unpacked files"
# shellcheck disable=SC2010 # names nightly-layout wrote
equal "edge: SHA256SUMS covers every file beside it" \
  "$(awk '{ print $2 }' "$dir/unpacked/SHA256SUMS" | LC_ALL=C sort | paste -sd' ')" "$(cd "$dir/unpacked" && ls | grep -v SHA256SUMS | LC_ALL=C sort | paste -sd' ')"
cmp -s "$dir/unpacked/vm-boot" "$ROOT/test/vm-image/vm-boot" || fail "edge: the published vm-boot is not the repository's"
equal "edge: version" "$(field .version)" "2026.10.09.431"
equal "edge: channel" "$(field .channel)" "edge"
equal "edge: url" "$(field .url)" "https://nightly.example/edge/2026.10.09.431/omarchy-edge-2026.10.09.431.iso"
equal "edge: sha256 is the ISO's" "$(field .sha256)" "$(sha256sum "$dir/omarchy-edge-2026.10.09.431.iso" | cut -d' ' -f1)"
equal "edge: size is the ISO's" "$(field .size)" "$(stat -c %s "$dir/omarchy-edge-2026.10.09.431.iso")"
equal "edge: iso_commit" "$(field .iso_commit)" "$ISO_COMMIT"
equal "edge: omarchy_version, once" "$(field .omarchy_version)" "4.0.0.r6818.gc352b62-2"
equal "edge: omarchy_commit" "$(field .omarchy_commit)" "c352b62"
equal "edge: kernel" "$(field .kernel)" "7.2.8-5-omarchy-bore"
equal "edge: image address" "$(field .vm.url)" "https://nightly.example/edge/2026.10.09.431/omarchy-edge-2026.10.09.431.qcow2"
equal "edge: image checksum is the image's" "$(field .vm.sha256)" "$(sha256sum "$dir/omarchy-edge-2026.10.09.431.qcow2" | cut -d' ' -f1)"
equal "edge: image size is the image's" "$(field .vm.size)" "$(stat -c %s "$dir/omarchy-edge-2026.10.09.431.qcow2")"
equal "edge: the ISO and the image differ only in their ending" "$(field .url | sed 's/\.iso$//')" "$(field .vm.url | sed 's/\.qcow2$//')"
equal "edge: unpacked folder" "$(field .vm.unpacked)" "https://nightly.example/edge/2026.10.09.431/unpacked/"
equal "edge: every unpacked file listed is published" "$(field '.vm.unpacked_files[]' | LC_ALL=C sort | paste -sd' ')" "$(cd "$dir/unpacked" && ls | LC_ALL=C sort | paste -sd' ')"
[[ $(field .built_at) =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]] || fail "edge: built_at is '$(field .built_at)'"
# What a consumer does with the ISO's name: the first run of three or more
# dotted numbers is the version.
[[ $(basename "$(field .url)") =~ [0-9]+(\.[0-9]+){2,} ]] || fail "edge: the ISO's name carries no version"
equal "edge: the version read from the ISO's name" "${BASH_REMATCH[0]}" "2026.10.09.431"

# Stable: the image is published, the released ISO stays where it is.
rm -rf "$tmp/out"
echo "a released iso" >"$tmp/release/omarchy-4.0.4.iso"
sealed "$tmp/sealed-stable"
printf '%s\n' "omarchy 4.0.4-1" "/usr/lib/modules/7.2.5-3-omarchy/pkgbase is owned by linux-omarchy 7.2.5-3" "7.2.5-3-omarchy" >"$tmp/stable-packages"
"$layout" stable 4.0.4 stable/4.0.4/431 "$tmp/release/omarchy-4.0.4.iso" "$tmp/sealed-stable" "$tmp/stable-packages" "$tmp/out" >/dev/null
json=$tmp/out/stable/latest.json
equal "stable: no ISO is published" "$(find "$tmp/out" -name '*.iso*' | wc -l)" "0"
[[ -f $tmp/release/omarchy-4.0.4.iso ]] || fail "stable: the released ISO was moved away"
equal "stable: url is the release's" "$(field .url)" "https://iso.example/omarchy-4.0.4.iso"
equal "stable: sha256 is the ISO's" "$(field .sha256)" "$(sha256sum "$tmp/release/omarchy-4.0.4.iso" | cut -d' ' -f1)"
equal "stable: version" "$(field .version)" "4.0.4"
equal "stable: omarchy_version" "$(field .omarchy_version)" "4.0.4-1"
equal "stable: a release names no commit" "$(field .omarchy_commit)" ""
equal "stable: image address has the run number" "$(field .vm.url)" "https://nightly.example/stable/4.0.4/431/omarchy-4.0.4.qcow2"
equal "stable: unpacked folder" "$(field .vm.unpacked)" "https://nightly.example/stable/4.0.4/431/unpacked/"
(cd "$tmp/out/stable/4.0.4/431" && sha256sum -c --quiet omarchy-4.0.4.qcow2.sha256) || fail "stable: the image's checksum file does not match it"
(cd "$tmp/out/stable/4.0.4/431/unpacked" && sha256sum -c --quiet SHA256SUMS) || fail "stable: SHA256SUMS does not match the unpacked files"

# 4.5.0 is published with its architecture in the ISO's name. latest.json
# points at that name, and the image keeps the version's.
rm -rf "$tmp/out"
echo "a released x86 iso" >"$tmp/release/omarchy-4.5.0-x86.iso"
sealed "$tmp/sealed-x86"
"$layout" stable 4.5.0 stable/4.5.0/478 "$tmp/release/omarchy-4.5.0-x86.iso" "$tmp/sealed-x86" "$tmp/stable-packages" "$tmp/out" >/dev/null
equal "stable: url is the x86 release's" "$(field .url)" "https://iso.example/omarchy-4.5.0-x86.iso"
equal "stable: the image keeps the version's name" "$(field .vm.url)" "https://nightly.example/stable/4.5.0/478/omarchy-4.5.0.qcow2"
echo "a released aarch64 iso" >"$tmp/release/omarchy-4.5.0-aarch64.iso"
sealed "$tmp/sealed-arch"
refused "a released ISO of another architecture" "$layout" stable 4.5.0 stable/4.5.0/9 "$tmp/release/omarchy-4.5.0-aarch64.iso" "$tmp/sealed-arch" "$tmp/stable-packages" "$tmp/out7"
grep -q 'omarchy-4.5.0-aarch64.iso' "$tmp/refused.err" || fail "a released ISO of another architecture was refused for another reason"

# edge-aarch64: the ISO and latest.json, no image yet. The ARM install test
# answers with the Omarchy package (twice, as pacman does) and the kernel.
rm -rf "$tmp/out"
echo "an aarch64 iso" >"$tmp/release/omarchy-2026.10.09-aarch64-edge.iso"
printf '%s\n' "omarchy-dev 4.0.0.r7026.g51bfd1d-1" "omarchy-dev 4.0.0.r7026.g51bfd1d-1" "7.2.8-11-omarchy" >"$tmp/arm-packages"
"$layout" edge-aarch64 2026.10.09.431 edge-aarch64/2026.10.09.431 "$tmp/release/omarchy-2026.10.09-aarch64-edge.iso" \
  - "$tmp/arm-packages" "$tmp/out" >/dev/null
json=$tmp/out/edge-aarch64/latest.json
dir=$tmp/out/edge-aarch64/2026.10.09.431
equal "edge-aarch64: files published" "$(cd "$tmp/out" && find . -type f | LC_ALL=C sort | paste -sd' ')" \
  "./edge-aarch64/2026.10.09.431/omarchy-edge-2026.10.09.431-aarch64.iso ./edge-aarch64/2026.10.09.431/omarchy-edge-2026.10.09.431-aarch64.iso.sha256 ./edge-aarch64/latest.json"
(cd "$dir" && sha256sum -c --quiet ./*.sha256) || fail "edge-aarch64: the checksum file does not match the ISO"
equal "edge-aarch64: url" "$(field .url)" "https://nightly.example/edge-aarch64/2026.10.09.431/omarchy-edge-2026.10.09.431-aarch64.iso"
equal "edge-aarch64: arch" "$(field .arch)" "aarch64"
equal "edge-aarch64: omarchy_commit" "$(field .omarchy_commit)" "51bfd1d"
equal "edge-aarch64: kernel" "$(field .kernel)" "7.2.8-11-omarchy"
equal "edge-aarch64: no image is described" "$(field 'has("vm")')" "false"
[[ $(basename "$(field .url)") =~ [0-9]+(\.[0-9]+){2,} ]] || fail "edge-aarch64: the ISO's name carries no version"
equal "edge-aarch64: the version read from the ISO's name" "${BASH_REMATCH[0]}" "2026.10.09.431"
echo "another aarch64 iso" >"$tmp/release/omarchy-2026.10.09-aarch64-edge.iso"
refused "an aarch64 lane given a sealed image" "$layout" edge-aarch64 2026.10.09.432 edge-aarch64/2026.10.09.432 \
  "$tmp/release/omarchy-2026.10.09-aarch64-edge.iso" "$tmp/sealed-edge" "$tmp/arm-packages" "$tmp/out6"

# edge-snapdragon: the Snapdragon ISO the same way, under its own name.
rm -rf "$tmp/out"
echo "a snapdragon iso" >"$tmp/release/omarchy-2026.10.09-aarch64-snapdragon-edge.iso"
"$layout" edge-snapdragon 2026.10.09.431 edge-snapdragon/2026.10.09.431 "$tmp/release/omarchy-2026.10.09-aarch64-snapdragon-edge.iso" \
  - "$tmp/arm-packages" "$tmp/out" >/dev/null
json=$tmp/out/edge-snapdragon/latest.json
dir=$tmp/out/edge-snapdragon/2026.10.09.431
equal "edge-snapdragon: files published" "$(cd "$tmp/out" && find . -type f | LC_ALL=C sort | paste -sd' ')" \
  "./edge-snapdragon/2026.10.09.431/omarchy-edge-2026.10.09.431-snapdragon.iso ./edge-snapdragon/2026.10.09.431/omarchy-edge-2026.10.09.431-snapdragon.iso.sha256 ./edge-snapdragon/latest.json"
(cd "$dir" && sha256sum -c --quiet ./*.sha256) || fail "edge-snapdragon: the checksum file does not match the ISO"
equal "edge-snapdragon: url" "$(field .url)" "https://nightly.example/edge-snapdragon/2026.10.09.431/omarchy-edge-2026.10.09.431-snapdragon.iso"
equal "edge-snapdragon: channel" "$(field .channel)" "edge-snapdragon"
equal "edge-snapdragon: arch" "$(field .arch)" "aarch64"
equal "edge-snapdragon: no image is described" "$(field 'has("vm")')" "false"
echo "another snapdragon iso" >"$tmp/release/omarchy-2026.10.09-aarch64-snapdragon-edge.iso"
refused "a Snapdragon lane given a sealed image" "$layout" edge-snapdragon 2026.10.09.432 edge-snapdragon/2026.10.09.432 \
  "$tmp/release/omarchy-2026.10.09-aarch64-snapdragon-edge.iso" "$tmp/sealed-edge" "$tmp/arm-packages" "$tmp/out8"
refused "a channel nobody plans" "$layout" edge-riscv 2026.10.09.432 edge-riscv/2026.10.09.432 \
  "$tmp/release/omarchy-2026.10.09-aarch64-snapdragon-edge.iso" - "$tmp/arm-packages" "$tmp/out9"

# cloud-edge and cloud-edge-aarch64: compressed qcow2 + raw.zst and latest.json.
rm -rf "$tmp/out" "$tmp/cloud-x86"
mkdir -p "$tmp/cloud-x86"
echo "cloud x86 qcow2" >"$tmp/cloud-x86/omarchy-cloud-2026.10.09.431-x86_64.qcow2"
echo "cloud x86 raw zst" >"$tmp/cloud-x86/omarchy-cloud-2026.10.09.431-x86_64.raw.zst"
printf '%s\n' "omarchy-dev 4.0.0.r7100.ga1b2c3d-1" "6.18.71-2-lts" >"$tmp/cloud-packages"
"$layout" cloud-edge 2026.10.09.431 cloud-edge/2026.10.09.431 "$tmp/cloud-x86" - "$tmp/cloud-packages" "$tmp/out" >/dev/null
json=$tmp/out/cloud-edge/latest.json
dir=$tmp/out/cloud-edge/2026.10.09.431
equal "cloud-edge: files published" "$(cd "$tmp/out" && find . -type f | LC_ALL=C sort | paste -sd' ')" \
  "./cloud-edge/2026.10.09.431/omarchy-cloud-edge-2026.10.09.431-x86_64.qcow2 ./cloud-edge/2026.10.09.431/omarchy-cloud-edge-2026.10.09.431-x86_64.qcow2.sha256 ./cloud-edge/2026.10.09.431/omarchy-cloud-edge-2026.10.09.431-x86_64.raw.zst ./cloud-edge/2026.10.09.431/omarchy-cloud-edge-2026.10.09.431-x86_64.raw.zst.sha256 ./cloud-edge/latest.json"
(cd "$dir" && sha256sum -c --quiet ./*.sha256) || fail "cloud-edge: checksum mismatch"
equal "cloud-edge: channel" "$(field .channel)" "cloud-edge"
equal "cloud-edge: arch" "$(field .arch)" "x86_64"
equal "cloud-edge: url" "$(field .url)" "https://nightly.example/cloud-edge/2026.10.09.431/omarchy-cloud-edge-2026.10.09.431-x86_64.qcow2"
equal "cloud-edge: cloud.qcow2_url" "$(field .cloud.qcow2_url)" "https://nightly.example/cloud-edge/2026.10.09.431/omarchy-cloud-edge-2026.10.09.431-x86_64.qcow2"
equal "cloud-edge: cloud.raw_zst_url" "$(field .cloud.raw_zst_url)" "https://nightly.example/cloud-edge/2026.10.09.431/omarchy-cloud-edge-2026.10.09.431-x86_64.raw.zst"
equal "cloud-edge: kernel" "$(field .kernel)" "6.18.71-2-lts"
equal "cloud-edge: omarchy_commit" "$(field .omarchy_commit)" "a1b2c3d"
equal "cloud-edge: no vm section" "$(field 'has("vm")')" "false"

rm -rf "$tmp/out" "$tmp/cloud-arm"
mkdir -p "$tmp/cloud-arm"
echo "cloud arm qcow2" >"$tmp/cloud-arm/omarchy-cloud-2026.10.09.431-aarch64.qcow2"
"$layout" cloud-edge-aarch64 2026.10.09.431 cloud-edge-aarch64/2026.10.09.431 "$tmp/cloud-arm" - "$tmp/arm-packages" "$tmp/out" >/dev/null
json=$tmp/out/cloud-edge-aarch64/latest.json
equal "cloud-edge-aarch64: arch" "$(field .arch)" "aarch64"
equal "cloud-edge-aarch64: url" "$(field .url)" "https://nightly.example/cloud-edge-aarch64/2026.10.09.431/omarchy-cloud-edge-2026.10.09.431-aarch64.qcow2"
equal "cloud-edge-aarch64: raw_zst omitted when absent" "$(field '.cloud | has("raw_zst_url")')" "false"

rm -rf "$tmp/out" "$tmp/cloud-stable"
mkdir -p "$tmp/cloud-stable"
echo "cloud stable qcow2" >"$tmp/cloud-stable/omarchy-cloud-4.0.4-x86_64.qcow2"
printf '%s\n' "omarchy 4.0.4-1" "6.18.71-2-lts" >"$tmp/cloud-stable-packages"
"$layout" cloud-stable 4.0.4 cloud-stable/4.0.4/431 "$tmp/cloud-stable" - "$tmp/cloud-stable-packages" "$tmp/out" >/dev/null
json=$tmp/out/cloud-stable/latest.json
equal "cloud-stable: channel" "$(field .channel)" "cloud-stable"
equal "cloud-stable: arch" "$(field .arch)" "x86_64"
equal "cloud-stable: url" "$(field .url)" "https://nightly.example/cloud-stable/4.0.4/431/omarchy-cloud-stable-4.0.4-x86_64.qcow2"
equal "cloud-stable: omarchy_version" "$(field .omarchy_version)" "4.0.4-1"

rm -rf "$tmp/out" "$tmp/cloud-rc-arm"
mkdir -p "$tmp/cloud-rc-arm"
echo "cloud rc arm qcow2" >"$tmp/cloud-rc-arm/omarchy-cloud-2026.10.09.431-aarch64.qcow2"
"$layout" cloud-rc-aarch64 2026.10.09.431 cloud-rc-aarch64/2026.10.09.431 "$tmp/cloud-rc-arm" - "$tmp/cloud-stable-packages" "$tmp/out" >/dev/null
json=$tmp/out/cloud-rc-aarch64/latest.json
equal "cloud-rc-aarch64: channel" "$(field .channel)" "cloud-rc-aarch64"
equal "cloud-rc-aarch64: arch" "$(field .arch)" "aarch64"
equal "cloud-rc-aarch64: url" "$(field .url)" "https://nightly.example/cloud-rc-aarch64/2026.10.09.431/omarchy-cloud-rc-2026.10.09.431-aarch64.qcow2"
mkdir -p "$tmp/cloud-empty"
refused "a cloud lane without a qcow2" "$layout" cloud-edge 2026.10.09.432 cloud-edge/2026.10.09.432 "$tmp/cloud-empty" - "$tmp/cloud-packages" "$tmp/out10"
mkdir -p "$tmp/cloud-bad"
echo "x" >"$tmp/cloud-bad/a.qcow2"
refused "a cloud lane given a sealed dir" "$layout" cloud-edge 2026.10.09.432 cloud-edge/2026.10.09.432 "$tmp/cloud-bad" "$tmp/sealed-edge" "$tmp/cloud-packages" "$tmp/out11"

# Nothing half-made is described.
sealed "$tmp/sealed-short"; rm "$tmp/sealed-short/initrd"
refused "a sealed image without its initrd" "$layout" stable 4.0.4 stable/4.0.4/9 "$tmp/release/omarchy-4.0.4.iso" "$tmp/sealed-short" "$tmp/stable-packages" "$tmp/out2"
sealed "$tmp/sealed-x"; : >"$tmp/no-packages"
refused "an image that named no Omarchy package" "$layout" stable 4.0.4 stable/4.0.4/9 "$tmp/release/omarchy-4.0.4.iso" "$tmp/sealed-x" "$tmp/no-packages" "$tmp/out3"
sealed "$tmp/sealed-y"
refused "a released ISO under another version's name" "$layout" stable 4.0.5 stable/4.0.5/9 "$tmp/release/omarchy-4.0.4.iso" "$tmp/sealed-y" "$tmp/stable-packages" "$tmp/out4"
sealed "$tmp/sealed-z"
refused "a channel that does not exist" "$layout" rc 4.0.4 rc/4.0.4 "$tmp/release/omarchy-4.0.4.iso" "$tmp/sealed-z" "$tmp/stable-packages" "$tmp/out5"

# --------------------------------------------------------------- nightly-fetch
# The network is played by three stand-ins: gh lists the artifacts, curl gives
# the signed address, aria2c "downloads" a zip made here.
fetch="$ROOT/test/vm-image/nightly-fetch"
bash -n "$fetch"
if command -v zip >/dev/null && command -v unzip >/dev/null; then
  stubs=$tmp/stubs; mkdir -p "$stubs" "$tmp/payload/edge/1"
  echo "an image" >"$tmp/payload/edge/1/omarchy-edge-1.qcow2"
  echo '{"version": "1"}' >"$tmp/payload/edge/latest.json"
  (cd "$tmp/payload" && zip -qr "$tmp/artifact.zip" .)
  zip_size=$(stat -c %s "$tmp/artifact.zip")
  cat >"$stubs/gh" <<STUB
#!/bin/bash
case "\$*" in
  "auth token") echo token ;;
  *"/runs/7/artifacts"*) printf '%s\\n' \${FETCH_IDS:-11 12} ;;
  *"/artifacts/"*) echo \${FETCH_SIZE:-$zip_size} ;;
esac
STUB
  cat >"$stubs/curl" <<'STUB'
#!/bin/bash
echo "${@: -1}" >>"$FETCH_LOG"; printf 'https://storage.example/signed'
STUB
  cat >"$stubs/aria2c" <<STUB
#!/bin/bash
echo aria2c >>"\$FETCH_LOG"
if [[ -n \${FETCH_FAIL_ONCE:-} && ! -e $tmp/failed ]]; then touch $tmp/failed; exit 1; fi
for arg in "\$@"; do case \$arg in --dir=*) dir=\${arg#--dir=} ;; --out=*) out=\${arg#--out=} ;; esac; done
cp "$tmp/artifact.zip" "\$dir/\$out"
STUB
  chmod +x "$stubs"/*
  fetched() { PATH="$stubs:$PATH" TMPDIR="$tmp" FETCH_LOG="$tmp/fetch.log" "$@"; }

  : >"$tmp/fetch.log"
  fetched "$fetch" omacom/omarchy-iso 7 nightly-edge-7 "$tmp/fetched" >/dev/null
  equal "fetch: the files of the artifact" "$(cd "$tmp/fetched" && find . -type f | LC_ALL=C sort | paste -sd' ')" "./edge/1/omarchy-edge-1.qcow2 ./edge/latest.json"
  grep -q "/artifacts/12/zip" "$tmp/fetch.log" || fail "fetch: of two artifacts with one name, the newer was not the one fetched"
  # shellcheck disable=SC2010 # names mktemp made
  equal "fetch: nothing left behind" "$(ls "$tmp" | grep -c 'nightly-fetch\.')" "0"

  : >"$tmp/fetch.log"; rm -f "$tmp/failed"
  FETCH_FAIL_ONCE=1 fetched "$fetch" omacom/omarchy-iso 7 nightly-edge-7 "$tmp/fetched-again" >/dev/null 2>&1
  equal "fetch: a failed download is tried again with a new address" "$(grep -c zip "$tmp/fetch.log")" "2"

  refused "an artifact that does not exist" env FETCH_IDS=" " PATH="$stubs:$PATH" TMPDIR="$tmp" FETCH_LOG="$tmp/fetch.log" "$fetch" omacom/omarchy-iso 7 nightly-edge-7 "$tmp/f3"
  refused "a download of the wrong size" env FETCH_SIZE=1 PATH="$stubs:$PATH" TMPDIR="$tmp" FETCH_LOG="$tmp/fetch.log" "$fetch" omacom/omarchy-iso 7 nightly-edge-7 "$tmp/f4"
  [[ ! -e $tmp/f4/edge ]] || fail "fetch: a download of the wrong size was unpacked"
  refused "an artifact larger than the free space" env FETCH_SIZE=9000000000000000 PATH="$stubs:$PATH" TMPDIR="$tmp" FETCH_LOG="$tmp/fetch.log" "$fetch" omacom/omarchy-iso 7 nightly-edge-7 "$tmp/f5"
  grep -q "MiB free" "$tmp/refused.err" || fail "fetch: too little room is not what was reported"
else
  echo "nightly-fetch tests skipped: no zip or unzip here"
fi

# ------------------------------------------------------------ release-iso-name
# curl is a stand-in that answers with ISO_STATUS, or fails as a network error
# does when it is "down".
named="$ROOT/test/vm-image/release-iso-name"
bash -n "$named"
mkdir -p "$tmp/iso-curl"
cat >"$tmp/iso-curl/curl" <<'STUB'
#!/bin/bash
url=${@: -1}
echo "$url" >>"$ISO_LOG"
[[ $ISO_STATUS == down ]] && { printf 000; echo "curl: (6) Could not resolve host" >&2; exit 6; }
if [[ -n ${ISO_FOUND:-} ]]; then
  [[ ${url##*/} == "$ISO_FOUND" ]] && printf 200 || printf 404
else
  printf '%s' "$ISO_STATUS"
fi
STUB
chmod +x "$tmp/iso-curl/curl"
iso_name() { env PATH="$tmp/iso-curl:$PATH" ISO_LOG="$tmp/iso.log" ISO_STATUS="$1" ISO_FOUND="${3:-}" "$named" "$2"; }

: >"$tmp/iso.log"
equal "iso name: a release published with its architecture" "$(iso_name 200 4.5.0)" "omarchy-4.5.0-x86.iso"
equal "iso name: the -x86 name is the one asked for" "$(cat "$tmp/iso.log")" "https://iso.example/omarchy-4.5.0-x86.iso"
equal "iso name: a release from before 4.5.0" "$(iso_name 404 4.0.6)" "omarchy-4.0.6.iso"
equal "iso name: a hyphenated RC published with -x86" "$(iso_name "" 4.6.0-rc1 omarchy-4.6.0-rc1-x86.iso)" "omarchy-4.6.0-rc1-x86.iso"
equal "iso name: an unhyphenated RC input finds the hyphenated -x86 ISO" "$(iso_name "" 4.6.0rc1 omarchy-4.6.0-rc1-x86.iso)" "omarchy-4.6.0-rc1-x86.iso"
equal "iso name: a hyphenated RC input finds an older unhyphenated ISO" "$(iso_name "" 4.5.0-rc1 omarchy-4.5.0rc1.iso)" "omarchy-4.5.0rc1.iso"
equal "iso name: an unhyphenated RC input finds an older unhyphenated ISO" "$(iso_name "" 4.5.0rc1 omarchy-4.5.0rc1.iso)" "omarchy-4.5.0rc1.iso"
refused "iso name: another answer than 200 or 404" iso_name 503 4.5.0
grep -q 'answered 503' "$tmp/refused.err" || fail "iso name: the answer was not named"
refused "iso name: a network error" iso_name down 4.5.0
grep -q 'could not reach' "$tmp/refused.err" || fail "iso name: a network error was not reported as one"

# upgrade-test.yml's version regex accepts stable releases and both RC spellings.
upgrade_re=$(sed -nE 's/.*\[\[ \$version =~ ([^ ]+) \]\].*/\1/p' "$ROOT/.github/workflows/upgrade-test.yml")
[[ -n $upgrade_re ]] || fail "upgrade-test: version regex not found"
for v in 4.5.0 4.0.6 4.6.0-rc1 4.5.0rc1; do
  [[ $v =~ $upgrade_re ]] || fail "upgrade-test: version regex rejected $v"
done
for v in 4.6.0--rc1 4.6.0-rc 4.6.0rc 4.6.0-beta1 ../4.6.0; do
  [[ ! $v =~ $upgrade_re ]] || fail "upgrade-test: version regex accepted $v"
done

# ------------------------------------------------------------- release-kernel
# upgrade-test.yml installs a release with the kernel it shipped.
kernel="$ROOT/test/vm-image/release-kernel"
bash -n "$kernel"
equal "kernel: a release before 4.0.4 installed linux" "$("$kernel" 4.0.3)" "linux"
equal "kernel: 4.0.4 moved to linux-omarchy" "$("$kernel" 4.0.4)" "linux-omarchy"
equal "kernel: a later release" "$("$kernel" 4.5.0)" "linux-omarchy"
equal "kernel: a hyphenated RC counts as its release" "$("$kernel" 4.5.0-rc2)" "linux-omarchy"
equal "kernel: an unhyphenated RC counts as its release" "$("$kernel" 4.6.0rc1)" "linux-omarchy"
equal "kernel: an RC of a release before 4.0.4" "$("$kernel" 4.0.3rc1)" "linux"
"$kernel" 4.0.3 >/dev/null || fail "kernel: a release before 4.0.4 is not answered successfully"
refused "kernel: something other than a version" "$kernel" ../4.0.4
refused "kernel: a suffix other than an RC" "$kernel" 4.0.4-beta1
grep -qE '^ +kernel=\$\(\./test/vm-image/release-kernel "\$version"\)$' "$ROOT/.github/workflows/upgrade-test.yml" ||
  fail "upgrade-test: the install no longer takes its kernel from release-kernel"

# -------------------------------------------------------------- nightly-rclone
wrapped="$ROOT/test/vm-image/nightly-rclone"
bash -n "$wrapped"
mkdir -p "$tmp/rc"
rclone_says() { # exit status, output lines...: a stand-in rclone
  local status=$1; shift
  { echo '#!/bin/bash'; printf 'echo %q >&2\n' "$@"; echo "exit $status"; } >"$tmp/rc/rclone"
  chmod +x "$tmp/rc/rclone"
}
rclone_says 0 "Transferred: 3 / 3, 100%"
out=$(PATH="$tmp/rc:$PATH" "$wrapped" copy a b)
[[ $out != *::warning::* ]] || fail "rclone: a clean upload was reported as a retry"
[[ $out == *"Transferred: 3 / 3"* ]] || fail "rclone: its output was not passed through"

rclone_says 0 "<3>ERROR : a.qcow2: Failed to copy: NotImplemented: Not Implemented" \
  "<3>ERROR : a.qcow2: Failed to copy: NotImplemented: Not Implemented" \
  "<3>ERROR : unpacked/vmlinuz: Failed to copy: NotImplemented: Not Implemented" \
  "<3>ERROR : Attempt 2/3 failed with 2 errors" "<3>ERROR : Attempt 3/3 succeeded"
out=$(PATH="$tmp/rc:$PATH" "$wrapped" copy a b)
[[ $out == *"::warning::rclone needed a retry for 2 file(s): a.qcow2 unpacked/vmlinuz"* ]] ||
  fail "rclone: a file that failed twice is not counted once: $(grep warning <<<"$out")"

rclone_says 3 "<3>ERROR : a.qcow2: Failed to copy: AccessDenied"
if PATH="$tmp/rc:$PATH" "$wrapped" copy a b >"$tmp/rc/out" 2>&1; then fail "rclone: a failed upload passed"; fi
equal "rclone: its exit status is kept" "$(PATH="$tmp/rc:$PATH" "$wrapped" copy a b >/dev/null 2>&1; echo $?)" "3"
if grep -q '::warning::' "$tmp/rc/out"; then fail "rclone: a failed upload was reported as a retry"; fi

# rclone reads every RCLONE_<FLAG> variable as that flag: RCLONE_VERSION=v1.75.2
# was "--version=v1.75.2" and stopped the publish before it uploaded anything.
# Only its remote's settings, RCLONE_CONFIG_*, belong in a workflow's environment.
flags=$(LC_ALL=C sed -nE 's/^[[:space:]]+(RCLONE_[A-Z0-9_]+):.*/\1/p' "$ROOT"/.github/workflows/*.yml | grep -v '^RCLONE_CONFIG_' | sort -u | paste -sd' ' || true)
[[ -z $flags ]] || fail "rclone: a workflow sets $flags, which rclone would read as flags"

# ----------------------------------------------------------- nightly-check-cdn
# curl is played by a stand-in that serves a directory, counts each file's
# fetches, and breaks the first CDN_BREAKS fetches of the files in CDN_BROKEN
# after 100 bytes, as the reset HTTP/2 stream did (exit 92).
checker="$ROOT/test/vm-image/nightly-check-cdn"
bash -n "$checker"
cdn=$tmp/cdn
mkdir -p "$cdn/bin" "$cdn/built/unpacked" "$cdn/count"
head -c 300000 /dev/urandom >"$cdn/built/a.iso"
head -c 300000 /dev/urandom >"$cdn/built/unpacked/vmlinuz"
cp -R "$cdn/built" "$cdn/served"
cat >"$cdn/bin/curl" <<'STUB'
#!/bin/bash
printf '%s\n' "$@" >"$CDN/args"
file=${*: -1}
file=${file#https://cdn.test/1/}
count=$CDN/count/${file//\//_}
fetches=$(( $(cat "$count" 2>/dev/null || echo 0) + 1 ))
echo "$fetches" >"$count"
if [[ " ${CDN_BROKEN:-} " == *" $file "* ]] && (( fetches <= ${CDN_BREAKS:-1} )); then
  head -c 100 "$CDN/served/$file"
  exit 92
fi
cat "$CDN/served/$file"
STUB
chmod +x "$cdn/bin/curl"
checked() { rm -f "$cdn/args" "$cdn/count"/*; env PATH="$cdn/bin:$PATH" CDN="$cdn" NIGHTLY_CHECK_DELAY=0 "$@" "$checker" "$cdn/built" https://cdn.test/1; }
fetches() { cat "$cdn/count/${1//\//_}"; }

curl_opt() { awk -v opt="$1" '$0 == opt { if (getline > 0) print; exit }' "$cdn/args"; }

out=$(checked)
[[ $out == *"2 files published and checked"* ]] || fail "cdn: a clean publish did not pass: $out"
[[ $out != *::warning::* ]] || fail "cdn: a clean publish was reported as a retry"
equal "cdn: curl bounds connect time" "$(curl_opt --connect-timeout)" "30"
equal "cdn: curl bounds total transfer time" "$(curl_opt --max-time)" "600"
equal "cdn: curl keeps stall speed limit" "$(curl_opt --speed-limit)" "1024"
equal "cdn: curl keeps stall speed time" "$(curl_opt --speed-time)" "60"

out=$(checked CDN_BROKEN=unpacked/vmlinuz) || fail "cdn: a transfer that broke once failed the check"
[[ $out == *"::warning::the CDN check needed a retry for 1 file(s): unpacked/vmlinuz"* ]] ||
  fail "cdn: a retried file was not named: $(grep warning <<<"$out")"
equal "cdn: a broken transfer is fetched again whole" "$(fetches unpacked/vmlinuz)" "2"

refused "cdn: a transfer that keeps breaking" checked CDN_BROKEN=a.iso CDN_BREAKS=9
equal "cdn: a transfer that keeps breaking is tried three times" "$(fetches a.iso)" "3"
grep -q 'could not be fetched in 3 attempts' "$tmp/refused.err" || fail "cdn: a file that never arrived was not named"

head -c 300000 /dev/urandom >"$cdn/served/a.iso"
refused "cdn: other bytes than were built" checked
equal "cdn: other bytes are not fetched again" "$(fetches a.iso)" "1"
grep -q 'a.iso serves' "$tmp/refused.err" || fail "cdn: a file with other bytes was not named"
cp "$cdn/built/a.iso" "$cdn/served/a.iso"

refused "cdn: nothing to check" env PATH="$cdn/bin:$PATH" CDN="$cdn" "$checker" "$tmp/no-such-dir" https://cdn.test/1

# publish runs on the amd64 Namespace runner: GitHub hosted runners crawl
# fetching multi-gigabyte files back from Cloudflare's CDN.
publish_runner=$(awk '
  /^jobs:$/ { jobs = 1; next }
  /^[^ #]/ { jobs = 0; in_publish = 0 }
  jobs && /^  [A-Za-z0-9_-]+: *(#.*)?$/ { job = $1; sub(/:.*/, "", job); in_publish = (job == "publish") }
  in_publish && /^    runs-on:/ {
    sub(/^    runs-on: */, ""); sub(/ +#.*$/, ""); gsub(/["\047]/, "")
    print; exit
  }
' "$ROOT/.github/workflows/nightly-build.yml")
equal "publish runs on the amd64 Namespace runner" "$publish_runner" "namespace-profile-linux-amd64-16x32"

# ------------------------------------------------------------ the install test
# The harness is a script that starts a VM when it is read; take the two
# functions out of it.
eval "$(sed -n '/^detect_packages() {$/,/^}$/p; /^installed_system_started() {$/,/^}$/p' "$harness")"
declare -F detect_packages installed_system_started >/dev/null || fail "the harness no longer has detect_packages and installed_system_started"

# shellcheck disable=SC2034,SC2154 # detect_packages reads ISO and sets the package names
packages_of() { ISO=$1; detect_packages; echo "$RUNTIME_PACKAGE $SETTINGS_PACKAGE"; }
equal "an edge ISO installs the -dev packages" "$(packages_of release/omarchy-2026.10.09-x86_64-edge.iso)" "omarchy-dev omarchy-settings-dev"
equal "a dev ISO installs the -dev packages" "$(packages_of release/omarchy-2026.10.09-x86_64-dev.iso)" "omarchy-dev omarchy-settings-dev"
equal "a released ISO installs the release packages" "$(packages_of release/omarchy-4.0.4.iso)" "omarchy omarchy-settings"
equal "a stable build installs the release packages" "$(packages_of /x/edge/omarchy-2026.10.09-x86_64-stable.iso)" "omarchy omarchy-settings"
equal "an aarch64 rc ISO installs the release packages" "$(packages_of release/omarchy-2026.10.20-aarch64-rc.iso)" "omarchy omarchy-settings"
equal "an aarch64 ISO with the debug key installs its channel's packages" "$(packages_of release/omarchy-2026.10.20-aarch64-devssh-quattro.iso)" "omarchy omarchy-settings"
equal "an edge aarch64 ISO with the debug key installs the -dev packages" "$(packages_of release/omarchy-2026.10.20-aarch64-devssh-edge.iso)" "omarchy-dev omarchy-settings-dev"

printf '%s\r\n' 'BdsDxe: loading Boot0002 "UEFI QEMU DVD-ROM QM00011 " from PciRoot(0x0)/Pci(0x1F,0x2)/Sata(0x5,0xFFFF,0x0)' \
  'BdsDxe: starting Boot0002 "UEFI QEMU DVD-ROM QM00011 " from PciRoot(0x0)/Pci(0x1F,0x2)/Sata(0x5,0xFFFF,0x0)' >"$tmp/serial"
if installed_system_started "$tmp/serial"; then fail "the installer's own boot counts as the installed system's"; fi
printf '%s\r\n' 'BdsDxe: loading Boot0005 "Limine" from HD(1,GPT,774175D2,0x800,0x400000)/\EFI\limine\limine_x64.efi' >>"$tmp/serial"
if installed_system_started "$tmp/serial"; then fail "loading Limine counts as having started it"; fi
printf '%s\r\n' 'BdsDxe: starting Boot0005 "Limine" from HD(1,GPT,774175D2,0x800,0x400000)/\EFI\limine\limine_x64.efi' >>"$tmp/serial"
installed_system_started "$tmp/serial" || fail "the installed system's Limine starting is not noticed"
if installed_system_started "$tmp/no-such-log"; then fail "a missing serial log counts as a started system"; fi


# ------------------------------------------------------------ vm-seal autologin
# vm-seal seals both edge (omarchy-system-login / greetd) and older stable
# releases (4.5.0, SDDM without omarchy-system-login).
seal_autologin=$(awk '
  /^  if command -v omarchy-system-login / { in_block = 1 }
  in_block { print; if (/^  fi$/) exit }
' "$ROOT/test/vm-image/vm-seal")
[[ $seal_autologin == *omarchy-system-login* && $seal_autologin == *autologin.conf* ]] ||
  fail "could not extract vm-seal autologin block"

run_seal_autologin() {
  local mode=$1 dir="$tmp/seal-$1" body
  mkdir -p "$dir/bin"
  ln -sf "$(command -v install)" "$dir/bin/install"
  case $mode in
    greetd)
      cat >"$dir/bin/omarchy-system-login" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >"$SEAL_LOG"
STUB
      chmod +x "$dir/bin/omarchy-system-login"
      ;;
    sddm)
      printf '#!/bin/bash\nexit 0\n' >"$dir/bin/sddm"
      chmod +x "$dir/bin/sddm"
      ;;
    none) ;;
  esac
  # Quote the rewritten path via SEAL_ROOT so TMPDIR values with spaces work,
  # and keep PATH strictly to $dir/bin so real host binaries never leak in.
  # shellcheck disable=SC2016 # $SEAL_ROOT expands inside the subshell below
  body=${seal_autologin//\/etc\/sddm.conf.d\/autologin.conf/'"$SEAL_ROOT/etc/sddm.conf.d/autologin.conf"'}
  # shellcheck disable=SC2016 # $SEAL_ROOT expands inside the subshell below
  body=${body//install -d \/etc\/sddm.conf.d/'install -d "$SEAL_ROOT/etc/sddm.conf.d"'}
  env -i PATH="$dir/bin" SEAL_ROOT="$dir" SEAL_LOG="$dir/calls" "$BASH" -ec "$body"
}

run_seal_autologin greetd || fail "vm-seal autologin failed with omarchy-system-login"
equal "vm-seal uses omarchy-system-login when present" "$(cat "$tmp/seal-greetd/calls")" "omarchy --autologin"

run_seal_autologin sddm || fail "vm-seal autologin failed on SDDM release without omarchy-system-login"
equal "vm-seal writes SDDM autologin.conf when omarchy-system-login is absent" \
  "$(tr '\n' '|' <"$tmp/seal-sddm/etc/sddm.conf.d/autologin.conf")" \
  "[Autologin]|User=omarchy|Session=omarchy.desktop|"

refused "vm-seal fails when neither omarchy-system-login nor sddm exists" run_seal_autologin none
grep -Fxq "vm-seal: neither omarchy-system-login nor sddm found" "$tmp/refused.err" ||
  fail "vm-seal missing-login diagnostic mismatch: $(cat "$tmp/refused.err")"

echo "nightly tests passed"
