#!/bin/bash
#
# The x86_64 install job's "Report times" step summarises the variant's
# initial install: its install phases, first boot and everyday boot, which
# base-test.sh saves in that install's base folder. A job can leave more than
# one base folder behind — pxe-test.sh forces BIOS, so a job running every
# scenario also gets a -bios one with no install numbers in it. This runs the
# step's own script against fake test-runs trees, with base-test.sh's names
# for them, and checks it reports from the install's folder.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
WORKFLOW="$ROOT/.github/workflows/install-test.yml"

# The first "Report times" step (the x86_64 job's) as a script, with the two
# expressions GitHub would substitute filled in.
step_script() {
  awk '
    /^ *- name: Report times$/ && !found { found = 1; next }
    found && !indent && /^ *run: \|$/ { match($0, /^ */); indent = RLENGTH; next }
    indent {
      if ($0 !~ /^ *$/) { match($0, /^ */); if (RLENGTH <= indent) exit }
      print
    }
  ' "$WORKFLOW" | sed -e 's/\${{ matrix\.variant }}/$VARIANT/g' -e 's/\${{ env\.CHANNEL }}/edge/g'
}

script=$(step_script)
if [[ -z $script ]]; then
  echo "FAIL: no Report times step in ${WORKFLOW#"$ROOT/"}"
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# A base folder as a finished install leaves it.
install_dir() {
  mkdir -p "$1/runs/20261022-120000-boot"
  echo '{"started_at": 0, "finished_at": 312.4, "phases": [{"name": "image write", "elapsed": 41.0}]}' \
    >"$1/omarchy-install-timing.json"
  echo "Startup finished in 1.0s (firmware) + 2.0s (loader) + 3.0s (kernel) + 4.0s (userspace) = 10.0s" \
    >"$1/first-boot-systemd-analyze.txt"
  echo "Startup finished in 1.0s (firmware) + 2.0s (loader) + 2.5s (kernel) + 3.5s (userspace) = 9.0s" \
    >"$1/runs/20261022-120000-boot/systemd-analyze.txt"
  echo '{"system_state": "running"}' >"$1/runs/20261022-120000-boot/boot-timing.json"
}

# A folder pxe-test.sh leaves: its own run, no install numbers.
pxe_dir() {
  mkdir -p "$1/runs/20261022-130000-pxe"
  : >"$1/runs/20261022-130000-pxe/serial.log"
}

fails=0
report() { # desc, variant, options, variant env, install folder suffix, [pxe folder suffix]
  local desc=$1 dir="$work/$2"
  mkdir -p "$dir/test-runs"
  install_dir "$dir/test-runs/omarchy-9.9.9-integration$5"
  [[ -z ${6:-} ]] || pxe_dir "$dir/test-runs/omarchy-9.9.9-integration$6"
  local summary
  summary=$(cd "$dir" && VARIANT=$2 OPTIONS=$3 VARIANT_ENV=$4 GITHUB_STEP_SUMMARY="$dir/summary" \
    bash -euo pipefail -c "$script" >/dev/null 2>&1; cat "$dir/summary" 2>/dev/null || true)
  local want
  for want in "**Install:** 312.4 s across 1 phases" "| image write | 41 |" \
    "**First boot:** Startup finished in 2.0s (loader) + 3.0s (kernel) + 4.0s (userspace)" \
    "**Everyday boot:** Startup finished in 2.0s (loader) + 2.5s (kernel) + 3.5s (userspace)" "System state: running"; do
    if [[ $summary != *"$want"* ]]; then
      echo "FAIL: $desc: the summary lacks '$want'"; fails=1; return
    fi
  done
  echo "ok: $desc"
}

# Every install is encrypted, so every install folder ends in -luks.
report "default reports its install, not the PXE run's -bios folder" default "" "" "-luks" "-bios-luks"
# --bios: the PXE run, if any, shares the install's own folder.
report "bios reports its own -bios-bios folder" bios "--bios" "" "-bios-bios-luks"
report "a keyboard variant reports its -kb folder" kb-uk "" \
  "OMARCHY_INTEGRATION_KB_LAYOUT=uk" "-kb-uk-kbuk-luks" "-bios-kb-uk-kbuk-luks"
report "a no-AES variant reports its -cpu-aes folder" no-aes "" \
  "OMARCHY_INTEGRATION_CPU_FLAGS=-aes" "-no-aes-luks-cpu-aes"
report "a small disk reports its -24g folder" small-disk "" "OMARCHY_INTEGRATION_DISK_GB=24" "-small-disk-luks-24g"
report "the UKI variant reports its -uki folder" uki "" "OMARCHY_INTEGRATION_UKI=true" "-uki-luks-uki"
report "a Limine install reports its -limine folder" uki-limine "" \
  "OMARCHY_INTEGRATION_UKI=true OMARCHY_INTEGRATION_BOOT_LOADER=limine" "-uki-limine-luks-uki-limine" "-uki-limine-luks-uki"
report "the Dell XPS 16 variant reports its fake-hardware folder" dell-xps-16 "" \
  "OMARCHY_INTEGRATION_FAKE_PCI=8086:b0ff:038000,8086:fffe:040380 OMARCHY_INTEGRATION_CPU_MODEL=qemu64 OMARCHY_INTEGRATION_CPU_FLAGS=+aes,+ssse3,+sse4.1,+sse4.2,+popcnt,vendor=GenuineIntel,family=6,model=204 OMARCHY_INTEGRATION_BATTERY=true OMARCHY_INTEGRATION_ACPI_HIDS=OVTI08F4 OMARCHY_INTEGRATION_SMBIOS='manufacturer=Dell Inc.,sku=0DBA'" \
  "-dell-xps-16-luks-cpuaesssse3sse41sse42popcntvendorGenuineIntelfamily6model204"

# A variant that runs no everyday boot (usb2-4g runs only noop) leaves no
# -boot folder; the step still succeeds and reports the install.
dir="$work/no-boot"
mkdir -p "$dir/test-runs"
install_dir "$dir/test-runs/omarchy-9.9.9-integration-usb2-4g-luks"
rm -rf "$dir/test-runs/omarchy-9.9.9-integration-usb2-4g-luks/runs"
if (cd "$dir" && VARIANT=usb2-4g OPTIONS="" GITHUB_STEP_SUMMARY="$dir/summary" \
  VARIANT_ENV="OMARCHY_ISO_THROTTLE_BPS=31457280" \
  bash -euo pipefail -c "$script" >/dev/null 2>&1) && grep -qF "**Install:** 312.4 s" "$dir/summary"; then
  echo "ok: an install without an everyday boot still reports"
else
  echo "FAIL: an install without an everyday boot fails the report step"; fails=1
fi

# Rich report: ISO size, medium read, parallel substeps, and desktop startup lines.
dir="$work/rich-report"
mkdir -p "$dir/test-runs/omarchy-9.9.9-integration-luks/runs/20261022-120100-desktop" \
         "$dir/test-runs/omarchy-9.9.9-integration-luks/runs/20261022-120300-firmware-boot"
install_dir "$dir/test-runs/omarchy-9.9.9-integration-luks"
: >"$dir/test-runs/omarchy-9.9.9-integration-luks/runs/20261022-120300-firmware-boot/boot-tree.txt"
echo "6442450944" >"$dir/test-runs/iso-bytes"
echo "4294967296" >"$dir/test-runs/omarchy-9.9.9-integration-luks/medium-read-bytes.txt"
cat >"$dir/test-runs/omarchy-9.9.9-integration-luks/omarchy-install-timing.json" <<'JSON'
{"duration": 102.3, "phases": [
  {"name": "Finalizing boot and user", "elapsed": 7.4, "steps": [
    {"name": "Finalize boot", "elapsed": 7.2, "parallel": true},
    {"name": "Provision user", "elapsed": 1.1, "parallel": true}
  ]}
]}
JSON
echo '{"login_to_hyprland_s": 1.5, "login_to_desktop_s": 4.2, "login_to_settled_s": 6.8}' \
  >"$dir/test-runs/omarchy-9.9.9-integration-luks/runs/20261022-120100-desktop/desktop-timing.json"
rich_summary=$(cd "$dir" && VARIANT=default OPTIONS="" VARIANT_ENV="" GITHUB_STEP_SUMMARY="$dir/summary" \
  bash -euo pipefail -c "$script" >/dev/null 2>&1; cat "$dir/summary" 2>/dev/null || true)
for want in "**ISO size:** 6.00 GiB" "**Medium read:** 4.00 GiB" \
  "**Install:** 102.3 s across 1 phases" "| ↳ Finalize boot (parallel) | 7.2 |" \
  "**Desktop startup:** hyprland=1.5 s, desktop=4.2 s, settled=6.8 s"; do
  if [[ $rich_summary != *"$want"* ]]; then
    echo "FAIL: rich report summary lacks '$want'"; fails=1
  fi
done
echo '{"login_to_hyprland_s": 1.5, "login_to_desktop_s": null, "login_to_settled_s": 6.8}' \
  >"$dir/test-runs/omarchy-9.9.9-integration-luks/runs/20261022-120100-desktop/desktop-timing.json"
null_summary=$(cd "$dir" && VARIANT=default OPTIONS="" VARIANT_ENV="" GITHUB_STEP_SUMMARY="$dir/summary-null" \
  bash -euo pipefail -c "$script" >/dev/null 2>&1; cat "$dir/summary-null" 2>/dev/null || true)
if [[ $null_summary != *"**Desktop startup:** hyprland=1.5 s, desktop=–, settled=6.8 s"* ]]; then
  echo "FAIL: null desktop startup metric formatted poorly: $null_summary"; fails=1
fi
echo "ok: rich report prints ISO size, medium read, parallel substeps, and desktop startup"

((fails == 0))
