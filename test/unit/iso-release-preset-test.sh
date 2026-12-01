#!/bin/bash
#
# Preset releases (--preset cn) stay isolated from global builds and publish
# under omarchy-<preset>-<version>-<arch>.iso, and the manual release ISO
# workflow builds all 6 platform/preset combinations privately to Namespace.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)

fail() {
  [[ -z ${2:-} ]] || printf '%s\n' "$2" >&2
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

sandbox="$work/repo"
mkdir -p "$sandbox/bin" "$sandbox/release" "$sandbox/presets" "$work/stubs"
cp "$ROOT/bin/omarchy-iso-release" "$sandbox/bin/"
cp "$ROOT/presets/cn.json" "$sandbox/presets/"

printf '#!/bin/bash\nprintf "signature\\n" >"$1.sig"\n' >"$work/stubs/omarchy-iso-sign"
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >>"$TEST_LOG"\n' >"$work/stubs/omarchy-iso-upload"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >"$MAKE_ARGS_LOG"\n' >"$work/stubs/omarchy-iso-make"
chmod +x "$work/stubs"/*
export TEST_LOG="$work/uploads"
export MAKE_ARGS_LOG="$work/make-args"

release() {
  : >"$TEST_LOG"
  : >"$MAKE_ARGS_LOG"
  PATH="$work/stubs:$PATH" "$sandbox/bin/omarchy-iso-release" --no-make "$@" >/dev/null 2>&1
}

printf 'global-x86\n' >"$sandbox/release/omarchy-2099.01.01-x86_64-rc.iso"
printf 'cn-x86\n' >"$sandbox/release/omarchy-cn-2099.01.02-x86_64-rc.iso"
printf 'cn-arm\n' >"$sandbox/release/omarchy-cn-2099.01.02-aarch64-quattro.iso"
printf 'cn-snap\n' >"$sandbox/release/omarchy-cn-2099.01.03-aarch64-snapdragon-quattro.iso"
touch -d '2099-01-01' "$sandbox/release/omarchy-2099.01.01-x86_64-rc.iso"
touch -d '2099-01-02' "$sandbox/release/omarchy-cn-2099.01.02-x86_64-rc.iso" "$sandbox/release/omarchy-cn-2099.01.02-aarch64-quattro.iso"
touch -d '2099-01-03' "$sandbox/release/omarchy-cn-2099.01.03-aarch64-snapdragon-quattro.iso"

release --rc 9.9.9rc2 || fail "global rc release failed with a newer cn ISO beside it"
[[ $(cat "$sandbox/release/omarchy-9.9.9rc2-x86.iso") == global-x86 ]] ||
  fail "global release picked up a newer cn ISO"

release --rc --preset cn 9.9.9rc2 || fail "cn x86 rc release failed"
[[ $(cat "$sandbox/release/omarchy-cn-9.9.9rc2-x86.iso") == cn-x86 ]] ||
  fail "cn x86 release did not pick the cn ISO"
grep -qx "$sandbox/release/omarchy-cn-9.9.9rc2-x86.iso" "$TEST_LOG" ||
  fail "cn x86 release was not uploaded"

release --arch aarch64 --preset cn 9.9.9 || fail "cn aarch64 release failed"
[[ $(cat "$sandbox/release/omarchy-cn-9.9.9-aarch64.iso") == cn-arm ]] ||
  fail "cn aarch64 release picked up the newer Snapdragon build"

release --snapdragon --preset cn 9.9.9 || fail "cn snapdragon release failed"
[[ $(cat "$sandbox/release/omarchy-cn-9.9.9-snapdragon.iso") == cn-snap ]] ||
  fail "cn snapdragon release did not pick the cn Snapdragon ISO"

if release --preset missing 9.9.9; then
  fail "unknown preset was accepted"
fi
if release --preset ../cn 9.9.9; then
  fail "path-traversal preset was accepted"
fi
echo "ok - --preset isolates global and preset releases across all three platforms"

# Verify --preset is forwarded to omarchy-iso-make when building.
PATH="$work/stubs:$PATH" "$sandbox/bin/omarchy-iso-release" --rc --preset cn 9.9.9rc2 >/dev/null 2>&1 ||
  fail "build path with --preset failed"
grep -q -- '--preset cn' "$MAKE_ARGS_LOG" ||
  fail "omarchy-iso-release did not forward --preset cn to omarchy-iso-make: $(cat "$MAKE_ARGS_LOG")"
echo "ok - --preset is forwarded to omarchy-iso-make"

# Verify build-release-isos.yml builds all 6 ISOs privately on Namespace only.
wf="$ROOT/.github/workflows/build-release-isos.yml"
[[ -f $wf ]] || fail "missing .github/workflows/build-release-isos.yml"
grep -Eq '^  workflow_dispatch:' "$wf" || fail "workflow must trigger on workflow_dispatch"
grep -Eq '^  pull_request' "$wf" && fail "release build workflow must never trigger on pull_request"
grep -Fq 'namespace-actions/upload-artifact@' "$wf" || fail "workflow must upload to private Namespace storage"
grep -Eq 'uses:[[:space:]]*actions/upload-artifact@' "$wf" && fail "workflow must not upload unsigned release ISOs to public GitHub artifacts"
grep -Fq 'compression-level: 0' "$wf" || fail "workflow must set compression-level: 0 for ISOs"
grep -Fq -- '--no-cache' "$wf" || fail "release build workflow must pass --no-cache"
grep -Fq -- '--fast' "$wf" && fail "release build workflow must not pass --fast"
for leg in x86_64 x86_64-cn aarch64 aarch64-cn snapdragon snapdragon-cn; do
  grep -Eq "^ +- name: $leg$" "$wf" || fail "workflow matrix missing $leg"
done
echo "ok - build-release-isos.yml builds all 6 release ISOs privately on Namespace"
