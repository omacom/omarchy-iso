#!/bin/bash
#
# builder/build-iso.sh extract_runtime_metadata pulls required and optional
# runtime files from the published omarchy package in one bsdtar pass. bsdtar
# exits 1 with "Not found in archive" for any unmatched --include pattern, so
# optional members absent from older runtimes must not abort the build while
# real archive or I/O errors still fail.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

eval "$(sed -n '/^extract_runtime_metadata() {$/,/^}$/p' "$ROOT/builder/build-iso.sh")"
declare -F extract_runtime_metadata >/dev/null || fail "build-iso.sh has no extract_runtime_metadata"
# shellcheck disable=SC2016 # the call as written in build-iso.sh, unexpanded
grep -Fqx '  extract_runtime_metadata "$omarchy_pkg" /tmp/omarchy-pkglists' "$ROOT/builder/build-iso.sh" ||
  fail "build-iso.sh does not call extract_runtime_metadata"

make_pkg() {
  local src=$1 out=$2
  shift 2
  rm -rf "$src"
  mkdir -p "$src"
  local rel
  for rel in "$@"; do
    mkdir -p "$src/$(dirname "$rel")"
    printf '%s\n' "$rel" >"$src/$rel"
  done
  bsdtar --zstd -cf "$out" -C "$src" .
}

# 1. Older runtime missing optional/newer members still extracts present files cleanly.
make_pkg "$work/partial-src" "$work/partial.pkg.tar.zst" \
  usr/share/omarchy/install/omarchy-base.packages \
  usr/share/omarchy/install/omarchy-other.packages \
  usr/share/omarchy/install/provisioning/setup-form.sh \
  usr/share/omarchy/install/provisioning/progress-icon.sh \
  usr/share/omarchy/install/user/mise-work.sh \
  usr/share/omarchy/install/omarchy-aarch64-base.packages \
  usr/share/omarchy/install/omarchy-x86_64-only.packages \
  usr/bin/omarchy-hw-platform

mkdir -p "$work/out-partial"
extract_runtime_metadata "$work/partial.pkg.tar.zst" "$work/out-partial" 2>"$work/err" ||
  fail "partial runtime failed: $(cat "$work/err")"
[[ ! -s $work/err ]] || fail "partial runtime emitted unexpected stderr: $(cat "$work/err")"
for present in \
  usr/share/omarchy/install/omarchy-base.packages \
  usr/share/omarchy/install/omarchy-other.packages \
  usr/share/omarchy/install/provisioning/setup-form.sh \
  usr/share/omarchy/install/provisioning/progress-icon.sh \
  usr/share/omarchy/install/user/mise-work.sh \
  usr/share/omarchy/install/omarchy-aarch64-base.packages \
  usr/share/omarchy/install/omarchy-x86_64-only.packages \
  usr/bin/omarchy-hw-platform; do
  [[ -f $work/out-partial/$present ]] || fail "missing extracted member: $present"
done
for absent in \
  usr/share/omarchy/install/provisioning/kmscon.sh \
  usr/share/omarchy/install/provisioning/console-font.sh \
  usr/share/omarchy/install/provisioning/console-font.py \
  usr/share/omarchy/install/omarchy-other-aarch64.packages; do
  [[ ! -e $work/out-partial/$absent ]] || fail "unexpected member extracted: $absent"
done
echo "ok - extracts present members when optional or newer runtime files are absent"

# 2. Full runtime with every member present succeeds quietly.
make_pkg "$work/full-src" "$work/full.pkg.tar.zst" \
  usr/share/omarchy/install/omarchy-base.packages \
  usr/share/omarchy/install/omarchy-other.packages \
  usr/share/omarchy/install/provisioning/setup-form.sh \
  usr/share/omarchy/install/provisioning/progress-icon.sh \
  usr/share/omarchy/install/provisioning/kmscon.sh \
  usr/share/omarchy/install/provisioning/console-font.sh \
  usr/share/omarchy/install/provisioning/console-font.py \
  usr/share/omarchy/install/user/mise-work.sh \
  usr/share/omarchy/install/omarchy-aarch64-base.packages \
  usr/share/omarchy/install/omarchy-other-aarch64.packages \
  usr/share/omarchy/install/omarchy-x86_64-only.packages \
  usr/bin/omarchy-hw-platform

mkdir -p "$work/out-full"
extract_runtime_metadata "$work/full.pkg.tar.zst" "$work/out-full" 2>"$work/err" ||
  fail "full runtime failed: $(cat "$work/err")"
[[ ! -s $work/err ]] || fail "full runtime emitted unexpected stderr: $(cat "$work/err")"
[[ -f $work/out-full/usr/share/omarchy/install/provisioning/kmscon.sh ]] ||
  fail "kmscon.sh was not extracted from full runtime"
[[ -f $work/out-full/usr/share/omarchy/install/omarchy-other-aarch64.packages ]] ||
  fail "omarchy-other-aarch64.packages was not extracted from full runtime"
echo "ok - extracts all members from a complete runtime package"

# 3. Missing archive still fails with bsdtar's error on stderr.
mkdir -p "$work/out-missing"
if extract_runtime_metadata "$work/no-such-pkg.tar.zst" "$work/out-missing" 2>"$work/err"; then
  fail "nonexistent archive succeeded"
fi
[[ -s $work/err ]] || fail "nonexistent archive printed no error"
echo "ok - nonexistent archive fails and surfaces bsdtar stderr"

# 4. Truncated archive (even mid-stream after an early match) still fails.
mkdir -p "$work/trunc-src/usr/share/omarchy/install"
printf 'base\n' >"$work/trunc-src/usr/share/omarchy/install/omarchy-base.packages"
dd if=/dev/urandom of="$work/trunc-src/usr/share/omarchy/blob.bin" bs=1024 count=2048 2>/dev/null
bsdtar --zstd -cf "$work/trunc-full.pkg.tar.zst" -C "$work/trunc-src" \
  usr/share/omarchy/install/omarchy-base.packages usr/share/omarchy/blob.bin
head -c 500000 "$work/trunc-full.pkg.tar.zst" >"$work/trunc.pkg.tar.zst"
mkdir -p "$work/out-trunc"
if extract_runtime_metadata "$work/trunc.pkg.tar.zst" "$work/out-trunc" 2>"$work/err"; then
  fail "truncated archive succeeded"
fi
grep -qi "truncated" "$work/err" || fail "truncated archive did not surface truncation error: $(cat "$work/err")"
echo "ok - truncated archive fails and surfaces the truncation error"
