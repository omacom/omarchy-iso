#!/bin/bash
#
# Unit tests for the checksum sidecar omarchy-iso-release writes and
# omarchy-iso-upload ships. Both scripts derive everything from their own
# location and their argument, so each case runs against a throwaway sandbox
# with the real script copied in and rclone/sign/upload stubbed out.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)

pass() {
  printf 'ok - %s\n' "$1"
}

fail() {
  local description="$1"
  local detail="${2:-}"

  [[ -n $detail ]] && printf '%s\n' "$detail" >&2
  printf 'not ok - %s\n' "$description" >&2
  exit 1
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# omarchy-iso-release resolves its release directory from the script's own
# path, so relocating the script is what points it at the sandbox.
sandbox="$work/repo"
mkdir -p "$sandbox/bin" "$sandbox/release" "$work/stubs"
cp "$ROOT/bin/omarchy-iso-release" "$sandbox/bin/"
printf 'not really an iso\n' >"$sandbox/release/omarchy-2099.01.01-x86_64-quattro.iso"

cat >"$work/stubs/omarchy-iso-sign" <<'STUB'
#!/bin/bash
printf 'signature\n' >"$1.sig"
STUB

cat >"$work/stubs/omarchy-iso-upload" <<'STUB'
#!/bin/bash
printf 'upload %s\n' "$*" >>"$TEST_LOG"
STUB

# Log one argument per field rather than "$*": the point of several cases below
# is that a path survives as a single argument, which "$*" cannot show. The
# uploader names each file through --files-from, so the stub logs the name in
# the list in place of the list's path.
cat >"$work/stubs/rclone" <<'STUB'
#!/bin/bash
args=()
while (($#)); do
  if [[ $1 == --files-from ]]; then
    args+=("--files-from=$(<"$2")")
    shift 2
  else
    args+=("$1")
    shift
  fi
done
printf 'rclone'
printf '|%s' "${args[@]}"
printf '\n'
[[ -n ${RCLONE_FAIL_ON:-} && ${args[*]} == *"$RCLONE_FAIL_ON"* ]] && exit 1
exit 0
STUB

chmod +x "$work/stubs"/*

export TEST_LOG="$work/log"
: >"$TEST_LOG"

run_upload() {
  PATH="$work/stubs:$PATH" "$ROOT/bin/omarchy-iso-upload" "$@" >"$work/rclone-log" 2>"$work/upload-err"
}

PATH="$work/stubs:$PATH" "$sandbox/bin/omarchy-iso-release" --no-make 9.9.9 >/dev/null

release_iso="$sandbox/release/omarchy-9.9.9-x86.iso"
checksum_file="$release_iso.sha256"

[[ -f $checksum_file ]] ||
  fail "release writes a checksum beside the ISO" "missing: $checksum_file"
pass "release writes a checksum beside the ISO"

# The name in the file has to be the ISO alone. A build path in there verifies
# only on the release machine, which is the one machine that never needs it.
expected="$(sha256sum "$release_iso" | cut -d " " -f 1)  omarchy-9.9.9-x86.iso"
actual="$(cat "$checksum_file")"
[[ $actual == "$expected" ]] ||
  fail "the checksum names the ISO alone" "expected: $expected"$'\n'"actual:   $actual"
pass "the checksum names the ISO alone"

(cd "$sandbox/release" && sha256sum -c --status omarchy-9.9.9-x86.iso.sha256) ||
  fail "sha256sum -c verifies the ISO from its own directory"
pass "sha256sum -c verifies the ISO from its own directory"

# The whole point of the sidecar is catching bytes that changed after release,
# so prove it fails on bytes that changed after release.
printf 'corrupted\n' >>"$release_iso"
if (cd "$sandbox/release" && sha256sum -c --status omarchy-9.9.9-x86.iso.sha256 2>/dev/null); then
  fail "sha256sum -c rejects a corrupted ISO"
fi
pass "sha256sum -c rejects a corrupted ISO"

# An unreadable ISO must stop the release rather than publish an empty digest
# beside a stale sidecar from the previous one.
stale="$sandbox/release/omarchy-8.8.8-x86.iso.sha256"
printf 'deadbeef  omarchy-8.8.8-x86.iso\n' >"$stale"
rm "$sandbox/release/omarchy-2099.01.01-x86_64-quattro.iso"
printf 'not really an iso\n' >"$sandbox/release/omarchy-2099.01.02-x86_64-quattro.iso"
cp "$sandbox/release/omarchy-2099.01.02-x86_64-quattro.iso" "$sandbox/release/omarchy-8.8.8-x86.iso"
chmod 000 "$sandbox/release/omarchy-8.8.8-x86.iso"

set +e
PATH="$work/stubs:$PATH" "$sandbox/bin/omarchy-iso-release" --no-make 8.8.8 >/dev/null 2>&1
release_status=$?
set -e
chmod 644 "$sandbox/release/omarchy-8.8.8-x86.iso"

(( release_status != 0 )) ||
  fail "release stops when the ISO cannot be checksummed" "exit status was 0"
[[ "$(cat "$stale")" == "deadbeef  omarchy-8.8.8-x86.iso" ]] ||
  fail "a failed checksum leaves no half-written sidecar" "$(cat "$stale")"
pass "release stops when the ISO cannot be checksummed"

# Uploading: both sidecars go up with the ISO, and a missing one is skipped
# rather than handed to rclone as a path that does not exist.
export HOME="$work/home"
mkdir -p "$HOME/.config/rclone"
: >"$HOME/.config/rclone/rclone.conf"

# A space in the path is the case that tells a quoted argument from an unquoted
# one, so every upload case runs from a directory that has one.
mkdir -p "$work/release builds"
upload_iso="$work/release builds/omarchy-9.9.9.iso"
printf 'not really an iso\n' >"$upload_iso"
printf 'signature\n' >"$upload_iso.sig"
printf 'checksum\n' >"$upload_iso.sha256"

run_upload "$upload_iso"

for suffix in "" ".sig" ".sha256"; do
  grep -qF "rclone|copy|$work/release builds|Omarchy:omarchy/|-P|--files-from=omarchy-9.9.9.iso$suffix|" "$work/rclone-log" ||
    fail "upload ships the ISO, its signature and its checksum, path spaces intact" \
      "$(cat "$work/rclone-log")"
done
pass "upload ships the ISO, its signature and its checksum, path spaces intact"

rm "$upload_iso.sig"
run_upload "$upload_iso"

if grep -qF ".sig" "$work/rclone-log"; then
  fail "upload skips a sidecar that is not there" "$(cat "$work/rclone-log")"
fi
grep -qF -- "--files-from=omarchy-9.9.9.iso.sha256|" "$work/rclone-log" ||
  fail "upload still ships the checksum without a signature" "$(cat "$work/rclone-log")"
pass "upload skips a sidecar that is not there"

# A failed copy has to fail the upload even when a later copy succeeds, or a
# release reports success having published an ISO nobody can download.
printf 'signature\n' >"$upload_iso.sig"
set +e
RCLONE_FAIL_ON=".sig" run_upload "$upload_iso"
upload_status=$?
set -e
(( upload_status != 0 )) ||
  fail "a failed sidecar copy fails the upload" "$(cat "$work/rclone-log")"
grep -qF -- "--files-from=omarchy-9.9.9.iso.sha256|" "$work/rclone-log" ||
  fail "a failed sidecar copy still attempts the rest" "$(cat "$work/rclone-log")"
pass "a failed sidecar copy fails the upload without skipping the rest"

set +e
RCLONE_FAIL_ON="omarchy-9.9.9.iso" run_upload "$upload_iso"
upload_status=$?
set -e
(( upload_status != 0 )) ||
  fail "a failed ISO copy fails the upload" "$(cat "$work/rclone-log")"
pass "a failed ISO copy fails the upload"

# Publishing an ISO nobody can verify is the thing this change exists to stop,
# so the uploader says so out loud rather than exiting quietly.
rm "$upload_iso.sha256"
run_upload "$upload_iso"
grep -qF "nobody can verify" "$work/upload-err" ||
  fail "upload warns when there is no checksum to publish" "$(cat "$work/upload-err")"
pass "upload warns when there is no checksum to publish"

# Buildinfo sidecar: copy when sha256 matches, remove stale copy when absent,
# and refuse a mismatched buildinfo instead of publishing wrong metadata.
bi_iso="$sandbox/release/omarchy-2099.01.03-x86_64-quattro.iso"
rm -f "$sandbox/release"/omarchy-2099.*.iso "$sandbox/release"/omarchy-2099.*.iso.buildinfo
printf 'reproducible iso bytes\n' >"$bi_iso"
bi_sha=$(sha256sum "$bi_iso" | cut -d " " -f 1)
printf 'commit=deadbeef\nchannel=stable\narch=x86_64\nsource_date_epoch=1796222567\nsha256=%s\n' "$bi_sha" >"$bi_iso.buildinfo"

PATH="$work/stubs:$PATH" "$sandbox/bin/omarchy-iso-release" --no-make 9.9.10 >/dev/null
rel_bi="$sandbox/release/omarchy-9.9.10-x86.iso.buildinfo"
[[ -f $rel_bi ]] || fail "release copies matching buildinfo beside the release ISO" "missing: $rel_bi"
cmp -s "$bi_iso.buildinfo" "$rel_bi" || fail "copied buildinfo differs from source"
pass "release copies matching buildinfo beside the release ISO"

# When the source ISO has no buildinfo, any stale release buildinfo is removed.
rm "$bi_iso.buildinfo"
PATH="$work/stubs:$PATH" "$sandbox/bin/omarchy-iso-release" --no-make 9.9.10 >/dev/null
[[ ! -e $rel_bi ]] || fail "release removes stale buildinfo when source has none"
pass "release removes stale buildinfo when source has none"

# A mismatched or duplicate-digest buildinfo stops the release before uploading.
cat >"$work/stubs/omarchy-iso-upload" <<UPLOAD_STUB
#!/bin/bash
printf '%s\n' "\$*" >>"$work/upload-calls"
UPLOAD_STUB
chmod +x "$work/stubs/omarchy-iso-upload"
: >"$work/upload-calls"

for bad_bi in   "commit=deadbeef"$'\n'"sha256=0000000000000000000000000000000000000000000000000000000000000000"$'\n'   "commit=deadbeef"$'\n'"sha256=$bi_sha"$'\n'"sha256=0000000000000000000000000000000000000000000000000000000000000000"$'\n'; do
  printf '%s' "$bad_bi" >"$bi_iso.buildinfo"
  set +e
  PATH="$work/stubs:$PATH" "$sandbox/bin/omarchy-iso-release" --no-make 9.9.11 >/dev/null 2>"$work/bi-err"
  bi_status=$?
  set -e
  (( bi_status != 0 )) || fail "release refuses invalid/mismatched buildinfo"
  grep -qF "does not match" "$work/bi-err" ||
    fail "refused buildinfo did not report digest mismatch" "$(cat "$work/bi-err")"
  [[ ! -e "$sandbox/release/omarchy-9.9.11-x86.iso.buildinfo" ]] ||
    fail "refused buildinfo must not be copied to the release path"
  [[ ! -s "$work/upload-calls" ]] ||
    fail "refused buildinfo must stop before omarchy-iso-upload runs" "$(cat "$work/upload-calls")"
done
pass "release refuses mismatched or duplicate-digest buildinfo before upload"
