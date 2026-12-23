#!/bin/bash
#
# omarchy-iso-upload writes a published ISO once. iso.omarchy.org caches an
# ISO for a year, so other bytes under a published name would reach users
# beside a .sha256 and .sig that do not match them. This runs the real script
# with real rclone against a local remote and checks that a re-run of the same
# release passes, and that a re-spin under the same name is refused with
# nothing of it published.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
UPLOAD="$ROOT/bin/omarchy-iso-upload"

fails=0
check() { # desc, expected, actual
  if [[ $3 != "$2" ]]; then
    echo "FAIL: $1 (want '$2', got '$3')"; fails=1; return
  fi
  echo "ok: $1"
}

BOX=$(mktemp -d)
trap 'rm -rf "$BOX"' EXIT
export HOME=$BOX/home
mkdir -p "$HOME/.config/rclone" "$BOX/work" "$BOX/release"
# Omarchy:omarchy/ is a directory beside the working directory.
printf '[Omarchy]\ntype = local\n' >"$HOME/.config/rclone/rclone.conf"
cd "$BOX/work"

iso=$BOX/release/omarchy-9.9.9.iso
release() { # bytes, signature
  printf '%s' "$1" >"$iso"
  printf '%s  %s\n' "$(sha256sum "$iso" | cut -d' ' -f1)" "${iso##*/}" >"$iso.sha256"
  printf '%s' "$2" >"$iso.sig"
}
published() { cat "omarchy/$1" 2>/dev/null || echo missing; }
run() { "$UPLOAD" "$iso" >"$BOX/out" 2>&1 && echo 0 || echo $?; }

release "image-a" "signature-1"
check "a new release uploads" 0 "$(run)"
check "the ISO is published" "image-a" "$(published omarchy-9.9.9.iso)"
check "its signature is published" "signature-1" "$(published omarchy-9.9.9.iso.sig)"
sum_a=$(published omarchy-9.9.9.iso.sha256)

release "image-a" "signature-2"
check "a re-run of the same ISO, signed again, passes" 0 "$(run)"
check "the first signature stays" "signature-1" "$(published omarchy-9.9.9.iso.sig)"

release "image-b" "signature-3"
check "a re-spin under the same name is refused" 1 "$(run)"
check "the published ISO keeps its bytes" "image-a" "$(published omarchy-9.9.9.iso)"
check "its checksum stays" "$sum_a" "$(published omarchy-9.9.9.iso.sha256)"
check "its signature stays" "signature-1" "$(published omarchy-9.9.9.iso.sig)"
check "the refusal says to use a new name" 1 "$(grep -c 'new name' "$BOX/out")"

# Fast S3 multipart defaults on the ISO upload (16 x 64M) with env override.
mkdir -p "$BOX/shim"
REAL_RCLONE=$(command -v rclone)
cat >"$BOX/shim/rclone" <<SHIM
#!/bin/bash
printf '%s %s\n' "\${RCLONE_S3_UPLOAD_CONCURRENCY-unset}" "\${RCLONE_S3_CHUNK_SIZE-unset}" >>"$BOX/rclone.env"
exec "$REAL_RCLONE" "\$@"
SHIM
chmod +x "$BOX/shim/rclone"

iso=$BOX/release/omarchy-9.9.10.iso
release "image-fast" "signature-fast"
: >"$BOX/rclone.env"
env -u RCLONE_S3_UPLOAD_CONCURRENCY -u RCLONE_S3_CHUNK_SIZE PATH="$BOX/shim:$PATH" "$UPLOAD" "$iso" >"$BOX/out" 2>&1
check "default ISO upload sets 16 x 64M" "16 64M" "$(sed -n '1p' "$BOX/rclone.env")"
check "sidecars do not inherit ISO multipart tuning" "unset unset" "$(sed -n '2p' "$BOX/rclone.env")"
check "default-tuned ISO publishes" "image-fast" "$(published omarchy-9.9.10.iso)"
check "default-tuned checksum publishes" "$(cat "$iso.sha256")" "$(published omarchy-9.9.10.iso.sha256)"
check "default-tuned signature publishes" "signature-fast" "$(published omarchy-9.9.10.iso.sig)"

iso=$BOX/release/omarchy-9.9.11.iso
release "image-custom" "signature-custom"
: >"$BOX/rclone.env"
RCLONE_S3_UPLOAD_CONCURRENCY=4 RCLONE_S3_CHUNK_SIZE=16M PATH="$BOX/shim:$PATH" "$UPLOAD" "$iso" >"$BOX/out" 2>&1
check "caller env overrides multipart tuning" "4 16M" "$(sed -n '1p' "$BOX/rclone.env")"
check "override-tuned ISO publishes" "image-custom" "$(published omarchy-9.9.11.iso)"

iso=$BOX/release/omarchy-9.9.12.iso
release "image-empty" "signature-empty"
: >"$BOX/rclone.env"
RCLONE_S3_UPLOAD_CONCURRENCY="" RCLONE_S3_CHUNK_SIZE="" PATH="$BOX/shim:$PATH" "$UPLOAD" "$iso" >"$BOX/out" 2>&1
check "empty env falls back cleanly to 16 x 64M" "16 64M" "$(sed -n '1p' "$BOX/rclone.env")"
check "empty env is unset on sidecars" "unset unset" "$(sed -n '2p' "$BOX/rclone.env")"

# Buildinfo sidecar uploads write-once alongside the ISO when present, does not
# inherit ISO multipart tuning, and refuses mismatched bytes on re-run.
iso=$BOX/release/omarchy-9.9.13.iso
release "image-bi" "signature-bi"
printf 'commit=abc123\nsource_date_epoch=1796222567\n' >"$iso.buildinfo"
: >"$BOX/rclone.env"
env -u RCLONE_S3_UPLOAD_CONCURRENCY -u RCLONE_S3_CHUNK_SIZE PATH="$BOX/shim:$PATH" "$UPLOAD" "$iso" >"$BOX/out" 2>&1
check "buildinfo sidecar publishes" "$(cat "$iso.buildinfo")" "$(published omarchy-9.9.13.iso.buildinfo)"
check "buildinfo does not inherit ISO multipart tuning" "unset unset" "$(sed -n '4p' "$BOX/rclone.env")"
check "identical buildinfo re-run passes" 0 "$(run)"

printf 'commit=xyz789\nsource_date_epoch=1796222567\n' >"$iso.buildinfo"
check "mismatched buildinfo re-run is refused" 1 "$(run)"
check "published buildinfo keeps original bytes" $'commit=abc123\nsource_date_epoch=1796222567' "$(published omarchy-9.9.13.iso.buildinfo)"

exit $fails
