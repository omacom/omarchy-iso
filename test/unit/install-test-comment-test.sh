#!/bin/bash
#
# Unit tests for test/install-test-comment: verifies colored regression and
# improvement formatting at each row's threshold, quiet rendering within noise,
# missing baselines, encrypted installs, ISO size / medium read, live boot,
# desktop readiness timings, sub-step breakdown, zero-second phase omission,
# and strict input validation.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
SCRIPT="$ROOT/test/install-test-comment"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

make_art() {
  local dir=$1 build=$2 inst=$3 fb=$4 eb=$5 p1=$6 p2=$7
  mkdir -p "$dir/runs/20261128-120000-boot"
  echo "success" >"$dir/status"
  echo "$build" >"$dir/build-seconds"
  cat >"$dir/omarchy-install-timing.json" <<JSON
{"started_at": 0, "finished_at": $inst, "phases": [
  {"name": "Installing Arch + Omarchy", "elapsed": $p1},
  {"name": "Finalizing boot and user", "elapsed": $p2}
]}
JSON
  echo "Startup finished in 1.0s (firmware) + 1.0s (loader) + 1.0s (kernel) + ${fb}s (userspace) = 5.0s" \
    >"$dir/first-boot-systemd-analyze.txt"
  echo "Startup finished in 1.0s (firmware) + 1.0s (loader) + 1.0s (kernel) + ${eb}s (userspace) = 5.0s" \
    >"$dir/runs/20261128-120000-boot/systemd-analyze.txt"
}

mkdir -p "$work/pr" "$work/base"
# x86_64: Build +12.0s (red), Install +7.4s (red), First boot +0.1s (neutral), Everyday boot -0.6s (green)
# aarch64: Build -11.0s (green), Install -1.7s (green), First boot +0.5s (red), Everyday boot +0.0s (neutral)
make_art "$work/base/install-test-1-1-x86_64" 70.0 13.4 3.8 3.8 3.7 0.3
make_art "$work/pr/install-test-2-1-x86_64"   82.0 20.8 3.9 3.2 4.1 7.4
make_art "$work/base/install-test-1-1-aarch64" 174.0 28.7 4.0 3.9 5.0 12.2
make_art "$work/pr/install-test-2-1-aarch64"   163.0 27.0 4.5 3.9 4.2 12.1

out=$("$SCRIPT" "$work/pr" "$work/base" success "https://example.invalid/run/2" "abcdef1234567890")

grep -Fq "| Build the ISO | 82.0 s | 🔴 **+12.0 s** | 163.0 s | 🟢 −11.0 s |" <<<"$out" || fail "Build row mismatch:\n$out"
grep -Fq "| Install | 20.8 s | 🔴 **+7.4 s** | 27.0 s | 🟢 −1.7 s |" <<<"$out" || fail "Install row mismatch:\n$out"
grep -Fq "| First boot (OS) | 5.9 s | +0.1 s | 6.5 s | 🔴 **+0.5 s** |" <<<"$out" || fail "First boot row mismatch:\n$out"
grep -Fq "| Everyday boot (OS) | 5.2 s | 🟢 −0.6 s | 5.9 s | +0.0 s |" <<<"$out" || fail "Everyday boot row mismatch:\n$out"
grep -Fq "systemd-analyze" <<<"$out" || fail "footnote should explain systemd-analyze:\n$out"
pass "summary table highlights regressions in red, wins in green, and labels OS boots clearly"

grep -Fq "| Phase | This PR | quattro | vs quattro |" <<<"$out" || fail "phase header missing vs quattro:\n$out"
grep -Fq "| Installing Arch + Omarchy | 4.1 s | 3.7 s | +0.4 s |" <<<"$out" || fail "neutral phase delta mismatch:\n$out"
grep -Fq "| Finalizing boot and user | 7.4 s | 0.3 s | 🔴 **+7.1 s** |" <<<"$out" || fail "red phase delta mismatch:\n$out"
grep -Fq "| Installing Arch + Omarchy | 4.2 s | 5.0 s | 🟢 −0.8 s |" <<<"$out" || fail "green phase delta mismatch:\n$out"
pass "phase breakdown colors >= 0.5 s regressions/improvements and keeps smaller deltas plain"

# Optional metrics are omitted when absent on both branches.
for absent in "| ISO size |" "| Live boot |" "| Medium read |" "| Install (encrypted) |" "| Login to Hyprland |" "| Login to desktop |" "| Login to settled desktop |"; do
  if grep -Fq "$absent" <<<"$out"; then
    fail "unexpected optional row $absent when data absent:\n$out"
  fi
done
pass "optional rows stay omitted when neither PR nor baseline supplies them"

# Missing baseline renders en-dashes cleanly without color markers.
mkdir -p "$work/empty-base"
out_nobase=$("$SCRIPT" "$work/pr" "$work/empty-base" success "https://example.invalid/run/2" "abcdef1234567890")
grep -Fq "| Install | 20.8 s | – | 27.0 s | – |" <<<"$out_nobase" || fail "missing baseline mismatch:\n$out_nobase"
grep -Fq "| Finalizing boot and user | 7.4 s | – | – |" <<<"$out_nobase" || fail "missing phase baseline mismatch:\n$out_nobase"
pass "missing baseline renders en-dashes cleanly"

# Rich metrics: ISO size, Live boot, Medium read, Install (encrypted), Login to desktop,
# Login to settled desktop, sub-steps, and omission of < 0.05 s phases on both branches.
mkdir -p "$work/rich-base/install-test-1-1-x86_64/runs/20261128-120000-boot" \
         "$work/rich-base/install-test-1-1-x86_64/runs/20261128-120100-desktop" \
         "$work/rich-base/install-test-encrypted-1-1-x86_64" \
         "$work/rich-pr/install-test-2-1-x86_64/runs/20261128-120000-boot" \
         "$work/rich-pr/install-test-2-1-x86_64/runs/20261128-120100-desktop" \
         "$work/rich-pr/install-test-encrypted-2-1-x86_64"
echo "success" >"$work/rich-pr/install-test-2-1-x86_64/status"
echo "success" >"$work/rich-pr/install-test-encrypted-2-1-x86_64/status"
echo "80" >"$work/rich-base/install-test-1-1-x86_64/build-seconds"
echo "79" >"$work/rich-pr/install-test-2-1-x86_64/build-seconds"
# Base ISO: 6.00 GiB (6442450944), PR ISO: 6.00 GiB + 64 MiB (6509559808) -> +64 MiB (red)
echo "6442450944" >"$work/rich-base/install-test-1-1-x86_64/iso-bytes"
echo "6509559808" >"$work/rich-pr/install-test-2-1-x86_64/iso-bytes"
# Base medium read: 4.00 GiB (4294967296), PR: 4.00 GiB - 60 MiB (4232052736) -> -60 MiB (green)
echo "4294967296" >"$work/rich-base/install-test-1-1-x86_64/medium-read-bytes.txt"
echo "4232052736" >"$work/rich-pr/install-test-2-1-x86_64/medium-read-bytes.txt"
cat >"$work/rich-base/install-test-1-1-x86_64/omarchy-install-timing.json" <<'JSON'
{
  "started_at": 0, "finished_at": 20.0, "live_boot_seconds": 5.0,
  "phases": [
    {"name": "Installing Arch + Omarchy", "elapsed": 4.0, "steps": [
      {"name": "Partition and format", "elapsed": 0.3},
      {"name": "Write root image", "elapsed": 2.8},
      {"name": "Tiny substep", "elapsed": 0.01}
    ]},
    {"name": "Finalizing boot and user", "elapsed": 7.5, "steps": [
      {"name": "Finalize boot", "elapsed": 7.4, "parallel": true},
      {"name": "Provision user", "elapsed": 0.6, "parallel": true}
    ]},
    {"name": "Configuring DNS resolver", "elapsed": 0.001}
  ]
}
JSON
cat >"$work/rich-pr/install-test-2-1-x86_64/omarchy-install-timing.json" <<'JSON'
{
  "started_at": 0, "finished_at": 13.0, "live_boot_seconds": 4.4,
  "phases": [
    {"name": "Installing Arch + Omarchy", "elapsed": 4.2, "steps": [
      {"name": "Partition and format", "elapsed": 0.3},
      {"name": "Write root image", "elapsed": 3.0},
      {"name": "Tiny substep", "elapsed": 0.02}
    ]},
    {"name": "Finalizing boot and user", "elapsed": 0.7, "steps": [
      {"name": "Finalize boot", "elapsed": 0.5, "parallel": true},
      {"name": "Provision user", "elapsed": 0.6, "parallel": true}
    ]},
    {"name": "Configuring DNS resolver", "elapsed": 0.002}
  ]
}
JSON
cat >"$work/rich-base/install-test-encrypted-1-1-x86_64/omarchy-install-timing.json" <<'JSON'
{"started_at": 0, "finished_at": 28.0, "phases": [{"name": "Installing Arch + Omarchy", "elapsed": 6.2}]}
JSON
cat >"$work/rich-pr/install-test-encrypted-2-1-x86_64/omarchy-install-timing.json" <<'JSON'
{"started_at": 0, "finished_at": 21.0, "phases": [{"name": "Installing Arch + Omarchy", "elapsed": 6.0}]}
JSON
echo "Startup finished in 1.0s (firmware) + 2.0s (loader) + 2.0s (kernel) + 1.0s (userspace) = 6.0s" \
  >"$work/rich-base/install-test-1-1-x86_64/first-boot-systemd-analyze.txt"
echo "Startup finished in 1.0s (firmware) + 2.0s (loader) + 2.0s (kernel) + 1.0s (userspace) = 6.0s" \
  >"$work/rich-pr/install-test-2-1-x86_64/first-boot-systemd-analyze.txt"
echo "Startup finished in 1.0s (firmware) + 2.0s (loader) + 2.0s (kernel) + 1.0s (userspace) = 6.0s" \
  >"$work/rich-base/install-test-1-1-x86_64/runs/20261128-120000-boot/systemd-analyze.txt"
echo "Startup finished in 1.0s (firmware) + 2.0s (loader) + 2.0s (kernel) + 1.0s (userspace) = 6.0s" \
  >"$work/rich-pr/install-test-2-1-x86_64/runs/20261128-120000-boot/systemd-analyze.txt"
mkdir -p "$work/rich-pr/install-test-2-1-x86_64/runs/20261128-120300-firmware-boot"
: >"$work/rich-pr/install-test-2-1-x86_64/runs/20261128-120300-firmware-boot/boot-tree.txt"
echo '{"login_to_hyprland_s": 0.7, "login_to_desktop_s": 2.4, "login_to_settled_s": 6.0}' \
  >"$work/rich-base/install-test-1-1-x86_64/runs/20261128-120100-desktop/desktop-timing.json"
echo '{"login_to_hyprland_s": 0.8, "login_to_desktop_s": 3.0, "login_to_settled_s": 5.4}' \
  >"$work/rich-pr/install-test-2-1-x86_64/runs/20261128-120100-desktop/desktop-timing.json"

out_rich=$("$SCRIPT" "$work/rich-pr" "$work/rich-base" success "https://example.invalid/run/9" "abcdef1234567890")
grep -Fq "| ISO size | 6.06 GiB | 🔴 **+64 MiB** |" <<<"$out_rich" || fail "ISO size mismatch:\n$out_rich"
grep -Fq "| Everyday boot (OS) | 5.0 s | +0.0 s |" <<<"$out_rich" || fail "firmware-boot directory hid Everyday boot:\n$out_rich"
grep -Fq "| Live boot | 4.4 s | 🟢 −0.6 s |" <<<"$out_rich" || fail "Live boot mismatch:\n$out_rich"
grep -Fq "| Medium read | 3.94 GiB | 🟢 −60 MiB |" <<<"$out_rich" || fail "Medium read mismatch:\n$out_rich"
grep -Fq "| Install (encrypted) | 21.0 s | 🟢 −7.0 s |" <<<"$out_rich" || fail "Install (encrypted) mismatch:\n$out_rich"
grep -Fq "| Login to Hyprland | 0.8 s | +0.1 s |" <<<"$out_rich" || fail "Login to Hyprland mismatch:\n$out_rich"
grep -Fq "| Login to desktop | 3.0 s | 🔴 **+0.6 s** |" <<<"$out_rich" || fail "Login to desktop mismatch:\n$out_rich"
grep -Fq "| Login to settled desktop | 5.4 s | 🟢 −0.6 s |" <<<"$out_rich" || fail "Login to settled desktop mismatch:\n$out_rich"
grep -Fq "| ↳ Write root image | 3.0 s | 2.8 s | +0.2 s |" <<<"$out_rich" || fail "substep mismatch:\n$out_rich"
grep -Fq "| ↳ Finalize boot (parallel) | 0.5 s | 7.4 s | 🟢 −6.9 s |" <<<"$out_rich" || fail "parallel substep win mismatch:\n$out_rich"
grep -Fq "<details><summary>Install phases, x86_64 (encrypted)</summary>" <<<"$out_rich" || fail "encrypted phases section missing:\n$out_rich"
if grep -Fq "Configuring DNS resolver" <<<"$out_rich"; then
  fail "sub-0.05s phase on both branches should be omitted:\n$out_rich"
fi
if grep -Fq "Tiny substep" <<<"$out_rich"; then
  fail "sub-0.05s substep on both branches should be omitted:\n$out_rich"
fi
grep -Fq "*1 phase under 0.05 s on both branches omitted.*" <<<"$out_rich" || fail "omission note missing:\n$out_rich"
pass "renders ISO size, live boot, medium read, encrypted install, desktop readiness, sub-steps, and omits zero-second noise"

# Rounding boundary: 1.00 - 0.55 = 0.45 rounds half-away-from-zero to +0.5 s in
# BOTH the summary table and the phase breakdown, coloring both consistently.
mkdir -p "$work/b-base" "$work/b-pr"
make_art "$work/b-base/install-test-1-1-x86_64" 70.0 13.0 0.55 0.55 0.55 0.55
make_art "$work/b-pr/install-test-2-1-x86_64"   70.0 13.0 1.00 1.00 1.00 1.00
out_b=$("$SCRIPT" "$work/b-pr" "$work/b-base" success "https://example.invalid/run/3" "1234567890abcdef")
grep -Fq "| First boot (OS) | 3.0 s | 🔴 **+0.5 s** |" <<<"$out_b" || fail "summary boundary rounding mismatch:\n$out_b"
grep -Fq "| Installing Arch + Omarchy | 1.0 s | 0.6 s | 🔴 **+0.5 s** |" <<<"$out_b" || fail "phase boundary rounding mismatch:\n$out_b"
pass "summary and phase tables share half-away-from-zero rounding at 0.45 boundary"

# Exact millisecond cutoffs: 3.050 - 2.600 = +0.450 -> +0.5 s (red), reversed ->
# -0.5 s (green), and 0.06 - 0.01 = +0.05 -> +0.1 s consistently in both tables.
mkdir -p "$work/c-base" "$work/c-pr"
make_art "$work/c-base/install-test-1-1-x86_64" 70.0 13.0 0.600 1.050 2.600 0.010
make_art "$work/c-pr/install-test-2-1-x86_64"   70.0 13.0 1.050 0.600 3.050 0.060
out_c=$("$SCRIPT" "$work/c-pr" "$work/c-base" success "https://example.invalid/run/4" "abcdef1234567890")
grep -Fq "| First boot (OS) | 3.1 s | 🔴 **+0.5 s** |" <<<"$out_c" || fail "3.050 vs 2.600 summary mismatch:\n$out_c"
grep -Fq "| Everyday boot (OS) | 2.6 s | 🟢 −0.5 s |" <<<"$out_c" || fail "2.600 vs 3.050 summary mismatch:\n$out_c"
grep -Fq "| Installing Arch + Omarchy | 3.1 s | 2.6 s | 🔴 **+0.5 s** |" <<<"$out_c" || fail "3.050 vs 2.600 phase mismatch:\n$out_c"
grep -Fq "| Finalizing boot and user | 0.1 s | 0.0 s | +0.1 s |" <<<"$out_c" || fail "0.06 vs 0.01 phase mismatch:\n$out_c"
pass "exact millisecond rounding matches in summary and phase tables across all cutoffs"

# Sub-millisecond precision is preserved before rounding to tenths, empty
# sanitized phase names do not shift columns, and malformed JSON exits non-zero.
mkdir -p "$work/d-base/install-test-1-1-x86_64" "$work/d-pr/install-test-2-1-x86_64"
echo "success" >"$work/d-pr/install-test-2-1-x86_64/status"
cat >"$work/d-base/install-test-1-1-x86_64/omarchy-install-timing.json" <<'JSON'
{"started_at": 1700000000.0, "finished_at": 1700000070.0, "phases": [
  {"name": "Sub-ms check", "elapsed": 2.6004},
  {"name": "!!!", "elapsed": 1.0}
]}
JSON
cat >"$work/d-pr/install-test-2-1-x86_64/omarchy-install-timing.json" <<'JSON'
{"started_at": 1700000000.4, "finished_at": 1700000071.35, "phases": [
  {"name": "Sub-ms check", "elapsed": 3.050},
  {"name": "Cell check", "elapsed": 3.0499},
  {"name": "!!!", "elapsed": 1.2}
]}
JSON
out_d=$("$SCRIPT" "$work/d-pr" "$work/d-base" success "https://example.invalid/run/5" "abcdef1234567890")
grep -Fq "| Install | 71.0 s | 🔴 **+1.0 s** |" <<<"$out_d" || fail "epoch timestamp exact +0.95 s install cutoff mismatch:\n$out_d"
grep -Fq "| Sub-ms check | 3.1 s | 2.6 s | +0.4 s |" <<<"$out_d" || fail "sub-ms delta mismatch:\n$out_d"
grep -Fq "| Cell check | 3.0 s | – | – |" <<<"$out_d" || fail "sub-ms cell mismatch:\n$out_d"
grep -Fq "|  | 1.2 s | 1.0 s | +0.2 s |" <<<"$out_d" || fail "empty sanitized phase name shifted columns:\n$out_d"
echo "{bad json" >"$work/d-pr/install-test-2-1-x86_64/omarchy-install-timing.json"
if "$SCRIPT" "$work/d-pr" "$work/d-base" success "https://example.invalid/run/5" "abcdef1234567890" >/dev/null 2>&1; then
  fail "malformed timing JSON must exit non-zero"
fi
pass "exact decimal rounding, empty sanitized phase names, and malformed JSON handling pass"

# Non-numeric / multiline string elapsed values must be rejected so they can
# never split lines or bypass the Markdown phase-name sanitizer.
cat >"$work/d-pr/install-test-2-1-x86_64/omarchy-install-timing.json" <<'JSON'
{"started_at": 1700000000.0, "finished_at": 1700000010.0, "phases": [
  {"name": "Phase", "elapsed": "1.0\n| Injected | 0.0 s |"}
]}
JSON
if "$SCRIPT" "$work/d-pr" "$work/d-base" success "https://example.invalid/run/5" "abcdef1234567890" >/dev/null 2>&1; then
  fail "multiline string elapsed value must exit non-zero"
fi
pass "rejects non-numeric and multiline string elapsed values"

# Zero-byte timing files (left behind when SSH timing collection fails) must be
# treated as missing so the workflow still posts the comment.
mkdir -p "$work/e-base/install-test-1-1-x86_64" "$work/e-pr/install-test-2-1-x86_64"
echo "success" >"$work/e-pr/install-test-2-1-x86_64/status"
: >"$work/e-base/install-test-1-1-x86_64/omarchy-install-timing.json"
: >"$work/e-pr/install-test-2-1-x86_64/omarchy-install-timing.json"
out_e=$("$SCRIPT" "$work/e-pr" "$work/e-base" success "https://example.invalid/run/6" "abcdef1234567890")
grep -Fq "| Install | – | – |" <<<"$out_e" || fail "zero-byte timing JSON broke summary:\n$out_e"
grep -Fq "[Run](https://example.invalid/run/6) · abcdef12" <<<"$out_e" || fail "zero-byte timing JSON dropped footer:\n$out_e"
if grep -Fq "<details>" <<<"$out_e"; then
  fail "zero-byte timing JSON should omit phase table:\n$out_e"
fi
# Zero-byte baseline timing JSON with valid PR timing JSON still renders phases with en-dashes.
cat >"$work/e-pr/install-test-2-1-x86_64/omarchy-install-timing.json" <<'JSON'
{"started_at": 1700000000.0, "finished_at": 1700000010.0, "phases": [{"name": "Phase A", "elapsed": 2.0}]}
JSON
out_e2=$("$SCRIPT" "$work/e-pr" "$work/e-base" success "https://example.invalid/run/6" "abcdef1234567890")
grep -Fq "| Phase A | 2.0 s | – | – |" <<<"$out_e2" || fail "zero-byte baseline timing JSON broke phase row:\n$out_e2"
pass "treats zero-byte timing JSON files as missing while keeping full comment output"

# Removed baseline phases/substeps stay visible, multi-attempt reruns pick the
# newest attempt per leg, duration beats epoch subtraction, hours parse in
# systemd-analyze, failed encrypted status renders, and malformed counters fail.
mkdir -p "$work/edge-base/install-test-1-1-x86_64"          "$work/edge-pr/install-test-2-1-x86_64"          "$work/edge-pr/install-test-encrypted-2-1-x86_64"          "$work/edge-pr/install-test-encrypted-2-2-x86_64"
echo "success" >"$work/edge-pr/install-test-2-1-x86_64/status"
echo "failure" >"$work/edge-pr/install-test-encrypted-2-1-x86_64/status"
echo "failure" >"$work/edge-pr/install-test-encrypted-2-2-x86_64/status"
echo "Startup finished in 1.0s (firmware) + 1h 2min 3s (userspace) = 1h 2min 4s"   >"$work/edge-pr/install-test-2-1-x86_64/first-boot-systemd-analyze.txt"
cat >"$work/edge-base/install-test-1-1-x86_64/omarchy-install-timing.json" <<'JSON'
{"started_at": 0, "finished_at": 15.0, "duration": 15.0, "phases": [
  {"name": "Kept phase", "elapsed": 3.0, "steps": [{"name": "Old substep", "elapsed": 1.2}]},
  {"name": "Removed phase", "elapsed": 2.5}
]}
JSON
cat >"$work/edge-pr/install-test-2-1-x86_64/omarchy-install-timing.json" <<'JSON'
{"started_at": 0, "finished_at": 99.0, "duration": 14.0, "phases": [
  {"name": "Kept phase", "elapsed": 3.0}
]}
JSON
cat >"$work/edge-pr/install-test-encrypted-2-1-x86_64/omarchy-install-timing.json" <<'JSON'
{"duration": 30.0, "phases": [{"name": "Installing Arch + Omarchy", "elapsed": 8.0}]}
JSON
cat >"$work/edge-pr/install-test-encrypted-2-2-x86_64/omarchy-install-timing.json" <<'JSON'
{"duration": 25.0, "phases": [{"name": "Installing Arch + Omarchy", "elapsed": 6.0}]}
JSON
out_edge=$("$SCRIPT" "$work/edge-pr" "$work/edge-base" failure "https://example.invalid/run/7" "abcdef1234567890")
grep -Fq "| Install | 14.0 s | 🟢 −1.0 s |" <<<"$out_edge" || fail "duration should take precedence over timestamps:
$out_edge"
grep -Fq "| Install (encrypted) | 25.0 s (❌ failure) | – |" <<<"$out_edge" || fail "newest encrypted attempt + failure status mismatch:
$out_edge"
grep -Fq "| First boot (OS) | 3723.0 s | – |" <<<"$out_edge" || fail "hours in systemd-analyze not parsed:
$out_edge"
grep -Fq "| Removed phase | – | 2.5 s | – |" <<<"$out_edge" || fail "baseline-only removed phase missing:
$out_edge"
grep -Fq "| ↳ Old substep | – | 1.2 s | – |" <<<"$out_edge" || fail "baseline-only removed substep missing:
$out_edge"

# Untrusted status value is allowlisted instead of rendered as raw Markdown.
echo "[injected](https://evil.invalid)" >"$work/edge-pr/install-test-2-1-x86_64/status"
echo "success" >"$work/edge-pr/install-test-encrypted-2-2-x86_64/status"
out_stat=$("$SCRIPT" "$work/edge-pr" "$work/edge-base" failure "https://example.invalid/run/7" "abcdef1234567890")
grep -Fq "| Result | ❌ unknown | |" <<<"$out_stat" || fail "untrusted status not allowlisted:
$out_stat"
echo "success" >"$work/edge-pr/install-test-2-1-x86_64/status"
echo "failure" >"$work/edge-pr/install-test-encrypted-2-2-x86_64/status"

# Failed encrypted run with baseline timing suppresses misleading colored delta.
mkdir -p "$work/edge-base/install-test-encrypted-1-1-x86_64"
echo '{"duration": 35.0, "phases": [{"name": "Installing Arch + Omarchy", "elapsed": 8.0}]}' \
  >"$work/edge-base/install-test-encrypted-1-1-x86_64/omarchy-install-timing.json"
out_enc_fail=$("$SCRIPT" "$work/edge-pr" "$work/edge-base" failure "https://example.invalid/run/7" "abcdef1234567890")
grep -Fq "| Install (encrypted) | 25.0 s (❌ failure) | – |" <<<"$out_enc_fail" \
  || fail "failed encrypted run must suppress delta:\n$out_enc_fail"

# Malformed optional metrics (truncated desktop-timing.json, bad iso-bytes) warn
# on stderr and degrade to missing rather than suppressing the entire PR comment.
printf '100\n200\n' >"$work/edge-pr/install-test-2-1-x86_64/iso-bytes"
mkdir -p "$work/edge-base/install-test-1-1-x86_64/runs/20261128-120100-desktop"
printf '{"login_to_desktop_s":' >"$work/edge-base/install-test-1-1-x86_64/runs/20261128-120100-desktop/desktop-timing.json"
opt_err="$work/opt.err"
out_opt=$("$SCRIPT" "$work/edge-pr" "$work/edge-base" failure "https://example.invalid/run/7" "abcdef1234567890" 2>"$opt_err")
grep -Fq "| Install | 14.0 s | 🟢 −1.0 s |" <<<"$out_opt" || fail "bad optional metric suppressed PR comment:\n$out_opt"
if grep -Fq "| ISO size |" <<<"$out_opt"; then
  fail "multiline iso-bytes should be ignored:\n$out_opt"
fi
grep -Fq "warning:" "$opt_err" || fail "bad optional metrics should warn on stderr"
rm -f "$work/edge-pr/install-test-2-1-x86_64/iso-bytes" \
      "$work/edge-base/install-test-1-1-x86_64/runs/20261128-120100-desktop/desktop-timing.json"
pass "union phases, multi-attempt selection, duration precedence, status allowlist, and resilient optional metrics pass"

# systemd-analyze bare "0" and multi-word labels like "(soft reboot #1)" parse cleanly.
mkdir -p "$work/sr-pr/install-test-9-1-x86_64"
echo "success" >"$work/sr-pr/install-test-9-1-x86_64/status"
echo "Startup finished in 0 (firmware) + 1.5s (soft reboot #1) + 0 (initrd) + 2.5s (userspace) = 4.0s" \
  >"$work/sr-pr/install-test-9-1-x86_64/first-boot-systemd-analyze.txt"
out_sr=$("$SCRIPT" "$work/sr-pr" "$work/empty-base" success "https://example.invalid/run/9" "abcdef1234567890")
grep -Fq "| First boot (OS) | 4.0 s | – |" <<<"$out_sr" || fail "bare 0 / multi-word systemd-analyze label mismatch:\n$out_sr"

# jobs.tsv: partial rerun keeps un-rerun default on attempt 1, drops stale
# attempt-1 encrypted timings when attempt 2 failed without uploading, ignores
# skipped legs/arches, and ranks worst statuses deterministically.
mkdir -p "$work/j-pr/install-test-10-1-x86_64" "$work/j-pr/install-test-encrypted-10-1-x86_64"
echo "success" >"$work/j-pr/install-test-10-1-x86_64/status"
echo "0" >"$work/j-pr/install-test-10-1-x86_64/medium-read-bytes.txt"
echo '{"duration": 18.0, "phases": [{"name": "Installing Arch + Omarchy", "elapsed": 4.0}]}' \
  >"$work/j-pr/install-test-10-1-x86_64/omarchy-install-timing.json"
echo '{"duration": 99.0, "phases": [{"name": "Installing Arch + Omarchy", "elapsed": 9.0}]}' \
  >"$work/j-pr/install-test-encrypted-10-1-x86_64/omarchy-install-timing.json"
printf '%s\t%s\t%s\t%s\n' \
  "x86_64: default" 1 "success" "2026-11-28T16:20:57Z" \
  "x86_64: encrypted" 1 "failure" "2026-11-28T16:20:57Z" \
  "x86_64: bios" 1 "cancelled" "2026-11-28T16:20:57Z" \
  "x86_64: default" 2 "success" "2026-11-28T16:20:57Z" \
  "x86_64: encrypted" 2 "failure" "2026-11-28T16:36:24Z" \
  "aarch64: install it unattended, boot the result" 1 "skipped" "2026-11-28T16:20:57Z" \
  >"$work/j-pr/jobs.tsv"
out_j=$("$SCRIPT" "$work/j-pr" "$work/empty-base" failure "https://example.invalid/run/10" "abcdef1234567890")
grep -Fq "| Result | ❌ failure | |" <<<"$out_j" || fail "jobs.tsv worst ranking mismatch:\n$out_j"
grep -Fq "| Install | 18.0 s | – |" <<<"$out_j" || fail "un-rerun default timing lost:\n$out_j"
grep -Fq "| Install (encrypted) | ❌ failure | – |" <<<"$out_j" || fail "stale encrypted attempt-1 timing leaked:\n$out_j"
if grep -Fq "aarch64" <<<"$out_j"; then
  fail "skipped aarch64 job should not create a fake column:\n$out_j"
fi
if grep -Fq "| Medium read |" <<<"$out_j"; then
  fail "zero medium-read-bytes should be treated as missing:\n$out_j"
fi

# Skipped encrypted leg must not force an "Install (encrypted) | ❌ skipped" row.
mkdir -p "$work/sk-pr/install-test-11-1-x86_64"
echo '{"duration": 15.0, "phases": [{"name": "Installing Arch + Omarchy", "elapsed": 4.0}]}' \
  >"$work/sk-pr/install-test-11-1-x86_64/omarchy-install-timing.json"
printf '%s\t%s\t%s\n' "x86_64: default" 1 "success" "x86_64: encrypted" 1 "skipped" >"$work/sk-pr/jobs.tsv"
out_sk=$("$SCRIPT" "$work/sk-pr" "$work/empty-base" success "https://example.invalid/run/11" "abcdef1234567890")
grep -Fq "| Result | ✅ passed | |" <<<"$out_sk" || fail "skipped encrypted broke x86_64 result:\n$out_sk"
if grep -Fq "Install (encrypted)" <<<"$out_sk"; then
  fail "skipped encrypted job should not render a row:\n$out_sk"
fi

# Fallback without jobs.tsv ranks encrypted failure above default success, and
# invalid UTF-8 / out-of-range Decimal exponents in optional metrics degrade cleanly.
mkdir -p "$work/fb-pr/install-test-12-1-x86_64/runs/20261128-120100-desktop" \
         "$work/fb-pr/install-test-encrypted-12-2-x86_64"
echo "success" >"$work/fb-pr/install-test-12-1-x86_64/status"
echo "failure" >"$work/fb-pr/install-test-encrypted-12-2-x86_64/status"
echo '{"duration": 16.0, "phases": [{"name": "Installing Arch + Omarchy", "elapsed": 4.0}]}' \
  >"$work/fb-pr/install-test-12-1-x86_64/omarchy-install-timing.json"
printf '\xff\xfe\n' >"$work/fb-pr/install-test-12-1-x86_64/iso-bytes"
echo '{"login_to_desktop_s": 1e9999999999, "login_to_settled_s": 5.0}' \
  >"$work/fb-pr/install-test-12-1-x86_64/runs/20261128-120100-desktop/desktop-timing.json"
fb_err="$work/fb.err"
out_fb=$("$SCRIPT" "$work/fb-pr" "$work/empty-base" failure "https://example.invalid/run/12" "abcdef1234567890" 2>"$fb_err")
grep -Fq "| Result | ❌ failure | |" <<<"$out_fb" || fail "fallback failed to rank encrypted failure over default success:\n$out_fb"
grep -Fq "| Install (encrypted) | ❌ failure | – |" <<<"$out_fb" || fail "fallback encrypted status mismatch:\n$out_fb"
grep -Fq "| Login to settled desktop | 5.0 s | – |" <<<"$out_fb" || fail "valid desktop metric lost next to bad exponent:\n$out_fb"
grep -Fq "warning:" "$fb_err" || fail "invalid UTF-8 / huge exponent should warn on stderr"
# Latest run directory rule: a newer desktop run without desktop-timing.json
# must not silently reuse an older desktop run's timing.
mkdir -p "$work/mix-pr/install-test-14-1-x86_64/runs/20261128-120100-desktop" \
         "$work/mix-pr/install-test-14-1-x86_64/runs/20261128-120500-desktop"
echo "success" >"$work/mix-pr/install-test-14-1-x86_64/status"
echo '{"login_to_desktop_s": 2.0}' >"$work/mix-pr/install-test-14-1-x86_64/runs/20261128-120100-desktop/desktop-timing.json"
out_mix=$("$SCRIPT" "$work/mix-pr" "$work/empty-base" success "https://example.invalid/run/14" "abcdef1234567890")
if grep -Fq "Login to desktop" <<<"$out_mix"; then
  fail "newer desktop run without timing should not reuse older desktop-timing.json:\n$out_mix"
fi

# "Re-run all jobs" where attempt 2's build fails drops stale attempt-1 timings,
# and a cancelled attempt 2 with no completed jobs drops stale attempt-1 artifacts.
mkdir -p "$work/ra-pr/install-test-15-1-x86_64"
echo "success" >"$work/ra-pr/install-test-15-1-x86_64/status"
echo '{"duration": 18.0, "phases": [{"name": "Installing Arch + Omarchy", "elapsed": 4.0}]}' \
  >"$work/ra-pr/install-test-15-1-x86_64/omarchy-install-timing.json"
printf '# attempt=2\n%s\t%s\t%s\t%s\n%s\t%s\t%s\t%s\n' \
  "x86_64: build the ISO" 1 "success" "2026-11-28T16:00:00Z" \
  "x86_64: build the ISO" 2 "failure" "2026-11-28T16:30:00Z" \
  >"$work/ra-pr/jobs.tsv"
out_ra=$("$SCRIPT" "$work/ra-pr" "$work/empty-base" failure "https://example.invalid/run/15" "abcdef1234567890")
grep -Fq "| Result | ❌ failure | |" <<<"$out_ra" || fail "rerun-all build failure result mismatch:\n$out_ra"
grep -Fq "| Install | – | – |" <<<"$out_ra" || fail "rerun-all leaked stale attempt-1 install timing:\n$out_ra"
printf '# attempt=2\n' >"$work/ra-pr/jobs.tsv"
out_empty=$("$SCRIPT" "$work/ra-pr" "$work/empty-base" cancelled "https://example.invalid/run/15" "abcdef1234567890")
grep -Fq "No completed architecture results for this attempt." <<<"$out_empty" \
  || fail "empty attempt-2 jobs.tsv leaked stale attempt-1 artifact:\n$out_empty"

# Truncated / overflowing encrypted timing JSON warns without killing the comment,
# and encrypted-only runs fall back to the encrypted artifact's build/ISO metrics.
mkdir -p "$work/eo-pr/install-test-encrypted-16-1-x86_64"
echo "failure" >"$work/eo-pr/install-test-encrypted-16-1-x86_64/status"
echo "92" >"$work/eo-pr/install-test-encrypted-16-1-x86_64/build-seconds"
echo "6442450944" >"$work/eo-pr/install-test-encrypted-16-1-x86_64/iso-bytes"
printf '{"duration":' >"$work/eo-pr/install-test-encrypted-16-1-x86_64/omarchy-install-timing.json"
eo_err="$work/eo.err"
out_eo=$("$SCRIPT" "$work/eo-pr" "$work/empty-base" failure "https://example.invalid/run/16" "abcdef1234567890" 2>"$eo_err")
grep -Fq "| Build the ISO | 92.0 s | – |" <<<"$out_eo" || fail "encrypted-only build-seconds fallback missing:\n$out_eo"
grep -Fq "| ISO size | 6.00 GiB | – |" <<<"$out_eo" || fail "encrypted-only iso-bytes fallback missing:\n$out_eo"
grep -Fq "| Install (encrypted) | ❌ failure | – |" <<<"$out_eo" || fail "truncated encrypted timing broke status:\n$out_eo"
grep -Fq "warning:" "$eo_err" || fail "truncated encrypted timing should warn on stderr"
echo '{"started_at": 0, "finished_at": 1e9999999, "phases": []}' \
  >"$work/eo-pr/install-test-encrypted-16-1-x86_64/omarchy-install-timing.json"
out_ov=$("$SCRIPT" "$work/eo-pr" "$work/empty-base" failure "https://example.invalid/run/16" "abcdef1234567890" 2>"$eo_err")
grep -Fq "| Install (encrypted) | ❌ failure | – |" <<<"$out_ov" || fail "overflowing encrypted timestamps broke comment:\n$out_ov"
pass "jobs.tsv reruns, firmware-boot isolation, truncated encrypted resilience, and encrypted-only ISO metrics pass"

# desktop-test.sh observer harness: verifies observe_desktop_startup invokes ssh
# under timeout, check_desktop_startup writes desktop-timing.json, unseen visual
# metrics fail hard, and arithmetic-injection flags are rejected.
observer_block=$(awk '
  /# --- begin desktop startup observer ---/ { keep = 1; next }
  /# --- end desktop startup observer ---/ { keep = 0 }
  keep
' "$ROOT/test/integration.d/desktop-test.sh")
[[ -n $observer_block ]] || fail "missing desktop startup observer markers in desktop-test.sh"

mock_bin="$work/mock-bin"
mkdir -p "$mock_bin" "$work/desk-run"
cat >"$mock_bin/ssh" <<'MOCKSSH'
#!/bin/bash
printf "hypr_seen=1\nunlocked_seen=1\ndesktop_seen=1\nsettled_seen=1\nhypr=0.500\ndesktop=2.100\nsettled=4.300\n"
MOCKSSH
chmod +x "$mock_bin/ssh"
desk_test_out=$(
  set -euo pipefail
  export PATH="$mock_bin:$PATH"
  export SSH_KEY=/dev/null SSH_PORT=2222 GUEST_USER=omarchy RUN_DIR="$work/desk-run" FAILURES=0
  # shellcheck disable=SC2034  # used inside eval'd ssh_guest_timed
  GUEST_SSH_OPTS=()
  log() { printf '%s\n' "$*"; }
  diagnose_login() { :; }
  capture_console() { echo "$1" >>"$RUN_DIR/shots"; }
  timeout() { echo "$*" >>"$RUN_DIR/timeouts"; command timeout "$@"; }
  eval "$observer_block"
  obs_out=$(observe_desktop_startup "10.00") || exit 11
  check_desktop_startup 0 "$obs_out" >/dev/null || exit 12
  jq -e '.login_to_hyprland_s == 0.5 and .login_to_desktop_s == 2.1 and .login_to_settled_s == 4.3' "$RUN_DIR/desktop-timing.json" >/dev/null || exit 13
  FAILURES=0
  unseen_rc=0
  check_desktop_startup 0 "$(printf 'hypr_seen=1\nunlocked_seen=1\ndesktop_seen=0\nsettled_seen=1\nhypr=0.500\ndesktop=\nsettled=4.300\n')" >"$RUN_DIR/unseen.out" || unseen_rc=$?
  (( unseen_rc != 0 && FAILURES == 1 )) || exit 16
  grep -Fq "not ok - the desktop bar is visible and the startup cover is gone" "$RUN_DIR/unseen.out" || exit 17
  grep -qx "failure-desktop-visible" "$RUN_DIR/shots" || exit 19
  [[ -s "$RUN_DIR/desktop-visible.txt" ]] || exit 20
  grep -q '^--foreground 15 ssh .*hyprctl .*layers' "$RUN_DIR/timeouts" || exit 21
  jq -e '.login_to_desktop_s == null and .login_to_settled_s == 4.3' "$RUN_DIR/desktop-timing.json" >/dev/null || exit 18
  if check_desktop_startup 0 "hypr_seen=1+\$(touch $work/pwned)" >/dev/null 2>&1; then
    exit 14
  fi
  [[ ! -e "$work/pwned" ]] || exit 15
  echo "observer-ok"
) || fail "desktop-test.sh observer/flag harness test failed"
[[ $desk_test_out == "observer-ok" ]] || fail "unexpected observer harness output: $desk_test_out"
pass "desktop-test.sh observer and flag-injection harness pass"
