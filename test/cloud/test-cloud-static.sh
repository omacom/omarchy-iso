#!/bin/bash
#
# Static, hygiene, and dry-run/functional contract tests for Omarchy Tiny Cloud
# Images (builder, configs, exporters, AWS/GCP publishers, boot test harness,
# and optional upstream Omarchy cloud-target contract).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd)

REQUIRE_SHELLCHECK=0
OMARCHY_DIR=""

usage() {
  cat <<'EOF'
Usage: test-cloud-static.sh [OPTIONS]

Run static, hygiene, and contract tests for the Omarchy Tiny Cloud Image pipeline.

Options:
  --omarchy-dir DIR      Also verify upstream Omarchy cloud-target files in DIR
  --require-shellcheck   Fail instead of skipping if shellcheck is unavailable
  -h, --help             Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  --omarchy-dir)
    [[ $# -ge 2 && -n ${2:-} ]] || { echo "Error: --omarchy-dir requires a path" >&2; exit 1; }
    OMARCHY_DIR="$2"
    shift 2
    ;;
  --require-shellcheck)
    REQUIRE_SHELLCHECK=1
    shift
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  *)
    echo "Error: unknown option: $1" >&2
    usage >&2
    exit 1
    ;;
  esac
done

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

pass() {
  PASS_COUNT=$(( PASS_COUNT + 1 ))
  printf 'ok - %s\n' "$*"
}

fail() {
  FAIL_COUNT=$(( FAIL_COUNT + 1 ))
  printf 'FAIL - %s\n' "$*" >&2
}

skip() {
  SKIP_COUNT=$(( SKIP_COUNT + 1 ))
  printf 'skip - %s\n' "$*"
}

assert_grep() {
  local desc="$1" pattern="$2"
  shift 2
  if grep -rEq -- "$pattern" "$@"; then
    pass "$desc"
  else
    fail "$desc (pattern not found: $pattern)"
  fi
}

assert_not_grep() {
  local desc="$1" pattern="$2"
  shift 2
  local hits
  hits=$(grep -rn -iE -- "$pattern" "$@" 2>/dev/null || true)
  if [[ -z $hits ]]; then
    pass "$desc"
  else
    fail "$desc"
    printf '%s\n' "$hits" >&2
  fi
}

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/omarchy-cloud-static.XXXXXX")
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

CLOUD_SCRIPTS=(
  "$REPO_ROOT/bin/omarchy-cloud-make"
  "$REPO_ROOT/bin/omarchy-cloud-export"
  "$REPO_ROOT/bin/omarchy-cloud-publish-aws"
  "$REPO_ROOT/bin/omarchy-cloud-publish-gcp"
  "$REPO_ROOT/builder/build-cloud-image.sh"
  "$REPO_ROOT/configs/cloud/bin/omarchy-cloud-tiny-setup"
  "$REPO_ROOT/configs/cloud/profile.d/omarchy-cloud-path.sh"
  "$REPO_ROOT/test/cloud/run-all.sh"
  "$REPO_ROOT/test/cloud/test-cloud-static.sh"
  "$REPO_ROOT/test/cloud/test-cloud-inspect.sh"
  "$REPO_ROOT/test/cloud/test-cloud-boot.sh"
)

echo "=== 1. File presence & bash -n syntax ==="
missing_scripts=0
for s in "${CLOUD_SCRIPTS[@]}"; do
  if [[ -f $s ]]; then
    if bash -n "$s"; then
      pass "bash -n ${s#"$REPO_ROOT"/}"
    else
      fail "bash -n ${s#"$REPO_ROOT"/}"
    fi
  else
    fail "missing required script: ${s#"$REPO_ROOT"/}"
    missing_scripts=1
  fi
done

for required_file in \
  "$REPO_ROOT/builder/cloud-tiny.packages" \
  "$REPO_ROOT/docs/cloud-images.md"; do
  if [[ -f $required_file ]]; then
    pass "present: ${required_file#"$REPO_ROOT"/}"
  else
    fail "missing required file: ${required_file#"$REPO_ROOT"/}"
  fi
done

if [[ -d $REPO_ROOT/configs/cloud ]]; then
  pass "present: configs/cloud/"
else
  fail "missing required directory: configs/cloud/"
fi

echo "=== 2. Shellcheck ==="
run_shellcheck() {
  local -a rel_paths=()
  local s
  for s in "${CLOUD_SCRIPTS[@]}"; do
    [[ -f $s ]] && rel_paths+=("${s#"$REPO_ROOT"/}")
  done
  if command -v shellcheck >/dev/null 2>&1; then
    (cd "$REPO_ROOT" && shellcheck "${rel_paths[@]}")
    return $?
  elif command -v docker >/dev/null 2>&1 && docker image inspect koalaman/shellcheck:stable >/dev/null 2>&1; then
    docker run --rm -v "$REPO_ROOT:/mnt:ro" -w /mnt koalaman/shellcheck:stable "${rel_paths[@]}"
    return $?
  elif command -v sudo >/dev/null 2>&1 && sudo -n docker image inspect koalaman/shellcheck:stable >/dev/null 2>&1; then
    sudo -n docker run --rm -v "$REPO_ROOT:/mnt:ro" -w /mnt koalaman/shellcheck:stable "${rel_paths[@]}"
    return $?
  else
    return 127
  fi
}

if (( missing_scripts == 0 )); then
  sc_rc=0
  sc_out=$(run_shellcheck 2>&1) || sc_rc=$?
  if (( sc_rc == 0 )); then
    pass "shellcheck clean on all cloud scripts"
  elif (( sc_rc == 127 )); then
    if (( REQUIRE_SHELLCHECK == 1 )); then
      fail "shellcheck unavailable (--require-shellcheck set)"
    else
      skip "shellcheck not installed (nor koalaman/shellcheck:stable Docker image accessible)"
    fi
  else
    fail "shellcheck reported issues:"
    printf '%s\n' "$sc_out" >&2
  fi
fi

echo "=== 3. Zero hardcoded secrets / company / personal identifiers ==="
# Construct denylist tokens dynamically so this test script does not self-match.
DENY_RE="37""signals|base""camp|bc""6|\\bdh""h\\b|hey\\.com|AKIA[0-9A-Z]{16}|BEGIN [A-Z ]*PRIVATE KEY"
SCAN_TARGETS=()
for t in \
  "$REPO_ROOT/bin/omarchy-cloud-make" \
  "$REPO_ROOT/bin/omarchy-cloud-export" \
  "$REPO_ROOT/bin/omarchy-cloud-publish-aws" \
  "$REPO_ROOT/bin/omarchy-cloud-publish-gcp" \
  "$REPO_ROOT/builder/build-cloud-image.sh" \
  "$REPO_ROOT/builder/cloud-tiny.packages" \
  "$REPO_ROOT/configs/cloud" \
  "$REPO_ROOT/docs/cloud-images.md" \
  "$REPO_ROOT/test/cloud/run-all.sh" \
  "$REPO_ROOT/test/cloud/test-cloud-inspect.sh" \
  "$REPO_ROOT/test/cloud/test-cloud-boot.sh"; do
  [[ -e $t ]] && SCAN_TARGETS+=("$t")
done
assert_not_grep "zero company/user names or embedded secrets in generic cloud image files" "$DENY_RE" "${SCAN_TARGETS[@]}"

echo "=== 4. Builder hygiene, drivers, packages & dual-arch contracts ==="
BUILD_SH="$REPO_ROOT/builder/build-cloud-image.sh"
MAKE_BIN="$REPO_ROOT/bin/omarchy-cloud-make"
PKG_LIST="$REPO_ROOT/builder/cloud-tiny.packages"
CLOUD_CFG="$REPO_ROOT/configs/cloud"

if [[ -f $BUILD_SH && -f $MAKE_BIN && -f $PKG_LIST && -d $CLOUD_CFG ]]; then
  assert_grep "builder clears /etc/machine-id to empty file" 'machine-id' "$BUILD_SH"
  assert_grep "builder removes baked SSH host keys" 'ssh_host_' "$BUILD_SH"
  assert_grep "builder writes /var/lib/omarchy/image/target with profile=cloud" 'profile=cloud' "$BUILD_SH"
  assert_grep "builder runs omarchy-apply-system --defer-provisioning --first-install" 'omarchy-apply-system.*--defer-provisioning' "$BUILD_SH"
  assert_grep "builder runs ldconfig and stamps /etc/.updated & /var/.updated" 'ldconfig' "$BUILD_SH"
  assert_grep "builder stamps /etc/.updated and /var/.updated" '\.updated' "$BUILD_SH"
  assert_grep "builder supports UEFI fallback BOOTX64.EFI and BOOTAA64.EFI" 'BOOTX64\.EFI|BOOTAA64\.EFI' "$BUILD_SH"
  assert_grep "builder supports x86_64 and aarch64" 'aarch64' "$MAKE_BIN" "$BUILD_SH"
  assert_grep "cloud-make emits .buildinfo reproducibility sidecar" 'buildinfo' "$MAKE_BIN" "$BUILD_SH"

  # Essential initramfs drivers for AWS Nitro, GCP, Hetzner, Azure, QEMU + vkms
  for mod in nvme ena virtio_blk virtio_net virtio_scsi vkms ext4 btrfs; do
    assert_grep "cloud initramfs/config includes driver/module: $mod" "\\b${mod}\\b" "$BUILD_SH" "$CLOUD_CFG"
  done

  # Essential packages in builder/cloud-tiny.packages (plus dynamic channel packages in build-cloud-image.sh)
  for pkg in cloud-init cloud-guest-utils tailscale gliff hyprland seatd openssh omarchy-tiny-background; do
    assert_grep "cloud-tiny.packages includes $pkg" "^[[:space:]]*${pkg}([[:space:]]|$)" "$PKG_LIST"
  done
  for pkg in omarchy-tiny-status omarchy-tiny-launcher; do
    assert_grep "cloud build includes $pkg" "\\b${pkg}\\b" "$PKG_LIST" "$BUILD_SH"
  done

  # Bloat packages MUST be absent from builder/cloud-tiny.packages
  assert_not_grep "cloud-tiny.packages excludes desktop/office/printer/audio bloat" \
    '^[[:space:]]*(libreoffice|cups|bluez|obsidian|steam|spotify|1password|vlc|gimp|kdenlive|obs-studio|thunderbird)' \
    "$PKG_LIST"

  # Cloud-init & systemd hygiene regression checks
  assert_grep "cloud-init config enables growpart/resizefs" 'growpart|resizefs' "$CLOUD_CFG" "$BUILD_SH"
  assert_grep "cloud-init config enables user linger for headless Tiny" 'enable-linger' "$CLOUD_CFG" "$BUILD_SH"
  assert_grep "cloud-init config adds seat/video/render/input groups" 'seat' "$CLOUD_CFG" "$BUILD_SH"
  assert_grep "builder NoExtract excludes omarchy-boot-systemd snapper backend marker" 'usr/lib/snapper/plugins/20-omarchy-boot' "$BUILD_SH"
  assert_grep "omarchy-cloud-tiny-setup.service orders after seatd.service" 'After=.*seatd\.service' "$CLOUD_CFG/systemd/omarchy-cloud-tiny-setup.service"
  assert_not_grep "fallback omarchy-tiny-headless.service avoids silent ConditionPathExists race" 'ConditionPathExists=/dev/dri/card0' "$CLOUD_CFG/systemd/omarchy-tiny-headless.service"
  # shellcheck disable=SC2016 # regex intentionally matches literal $PATH / ${PATH
  assert_grep "environment.d preserves mise/local user PATH entries" 'mise/shims|\$PATH|\$\{PATH' "$CLOUD_CFG/environment.d/50-omarchy-cloud.conf"
  assert_grep "omarchy-cloud-tiny-setup seeds unlocked passwordless default keyring" 'Default_keyring\.keyring' "$CLOUD_CFG/bin/omarchy-cloud-tiny-setup"
  assert_grep "builder seeds unlocked passwordless default keyring in /etc/skel" 'etc/skel/\.local/share/keyrings/Default_keyring\.keyring' "$BUILD_SH"
fi

echo "=== 5. CLI --dry-run & functional contract tests ==="
RAW_X86="$WORK_DIR/omarchy-tiny-cloud-2026.12.16-x86_64.raw"
RAW_ARM="$WORK_DIR/omarchy-tiny-cloud-2026.12.16-aarch64.raw"
truncate -s $((2 * 1024 * 1024)) "$RAW_X86"
truncate -s $((2 * 1024 * 1024)) "$RAW_ARM"

# Write a minimal valid GPT table onto RAW_X86 (2 MiB) so GPT relocation tests exercise real GPT headers!
if command -v sfdisk >/dev/null 2>&1; then
  printf 'label: gpt\nstart=2048, size=1024, type=U\n' | sfdisk --quiet "$RAW_X86" >/dev/null
fi
RAW_X86_SHA=$(sha256sum "$RAW_X86" | awk '{print $1}')
cat >"$RAW_X86.buildinfo" <<EOF
commit=deadbeef1234
channel=stable
arch=x86_64
version=2026.12.16
kernel=linux-lts
filesystem=ext4
disk_size=12G
source_date_epoch=1765843200
sha256=$RAW_X86_SHA
EOF

RAW_ARM_SHA=$(sha256sum "$RAW_ARM" | awk '{print $1}')
cat >"$RAW_ARM.buildinfo" <<EOF
commit=deadbeef1234
channel=edge
arch=aarch64
version=2026.12.16-edge
kernel=linux-omarchy
filesystem=ext4
disk_size=12G
source_date_epoch=1765843200
sha256=$RAW_ARM_SHA
EOF

# 5a. bin/omarchy-cloud-make --dry-run (x86_64 and aarch64)
if [[ -x $MAKE_BIN ]]; then
  if out=$("$MAKE_BIN" --dry-run --arch x86_64 --version 2026.12.16 2>&1); then
    if grep -q "omarchy-tiny-cloud-2026.12.16-x86_64.raw" <<<"$out"; then
      pass "omarchy-cloud-make --dry-run (x86_64)"
    else
      fail "omarchy-cloud-make --dry-run (x86_64) missing expected output path"
    fi
  else
    fail "omarchy-cloud-make --dry-run (x86_64) exited non-zero: $out"
  fi

  if out=$("$MAKE_BIN" --dry-run --arch aarch64 --edge --version 2026.12.16-edge 2>&1); then
    if grep -q "omarchy-tiny-cloud-2026.12.16-edge-aarch64.raw" <<<"$out"; then
      pass "omarchy-cloud-make --dry-run (aarch64)"
    else
      fail "omarchy-cloud-make --dry-run (aarch64) missing expected output path"
    fi
  else
    fail "omarchy-cloud-make --dry-run (aarch64) exited non-zero: $out"
  fi
fi

# 5b. bin/omarchy-cloud-export --dry-run + real raw.zst & gcp export
EXPORT_BIN="$REPO_ROOT/bin/omarchy-cloud-export"
if [[ -x $EXPORT_BIN ]]; then
  exp_dry=$("$EXPORT_BIN" --dry-run --formats all --sign "$RAW_X86")
  if grep -q "qemu-img convert -f raw -O qcow2" <<<"$exp_dry" &&
     grep -q "tar --format=oldgnu" <<<"$exp_dry" &&
     grep -q "qemu-img convert -f raw -O vpc -o subformat=fixed,force_size" <<<"$exp_dry" &&
     grep -q "omarchy-iso-sign" <<<"$exp_dry"; then
    pass "omarchy-cloud-export --dry-run --formats all --sign (x86_64)"
  else
    fail "omarchy-cloud-export --dry-run missing expected format commands"
  fi

  exp_dry_arm=$("$EXPORT_BIN" --dry-run --formats all "$RAW_ARM")
  if grep -q '"arch": "aarch64"' <<<"$exp_dry_arm" && grep -q '"channel": "edge"' <<<"$exp_dry_arm"; then
    pass "omarchy-cloud-export --dry-run metadata from .buildinfo (aarch64/edge)"
  else
    fail "omarchy-cloud-export --dry-run failed to parse aarch64 .buildinfo"
  fi

  # Real export for gcp + raw.zst (does not require qemu-img)
  OUT_DIR="$WORK_DIR/exports"
  "$EXPORT_BIN" --formats gcp,raw.zst --fast --output-dir "$OUT_DIR" "$RAW_X86" >/dev/null
  GCP_TAR="$OUT_DIR/omarchy-tiny-cloud-2026.12.16-x86_64-gcp.tar.gz"
  ZST_IMG="$OUT_DIR/omarchy-tiny-cloud-2026.12.16-x86_64.raw.zst"
  MANIFEST="$OUT_DIR/omarchy-tiny-cloud-2026.12.16-x86_64.manifest.json"

  if (cd "$OUT_DIR" && sha256sum -c "$(basename "$GCP_TAR").sha256" "$(basename "$ZST_IMG").sha256" >/dev/null); then
    pass "omarchy-cloud-export real gcp + raw.zst checksums verified"
  else
    fail "omarchy-cloud-export checksum sidecar verification failed"
  fi

  # Verify GNU oldgnu sparse tar format & 1 GiB aligned disk.raw + valid JSON manifest
  python3 - "$GCP_TAR" "$MANIFEST" <<'PYEOF'
import gzip, json, sys

gcp_tar, manifest_path = sys.argv[1:3]
with gzip.open(gcp_tar, "rb") as gz:
    hdr = gz.read(512)

name = hdr[:100].rstrip(b"\0")
magic = hdr[257:265]
typeflag = hdr[156:157]
assert name == b"disk.raw", f"unexpected tar entry name: {name!r}"
assert magic == b"ustar  \x00", f"expected oldgnu magic, got {magic!r}"
assert typeflag == b"S", f"expected GNU sparse typeflag b'S', got {typeflag!r}"

with open(manifest_path, "r", encoding="utf-8") as fh:
    m = json.load(fh)
assert m["schema_version"] == 1
assert m["dry_run"] is False
assert m["metadata"]["arch"] == "x86_64"
assert m["metadata"]["version"] == "2026.12.16"
assert len(m["artifacts"]) == 2
PYEOF
  pass "GCP tarball verified oldgnu sparse format (ustar  \\0, type S, disk.raw) & manifest JSON valid"

  # Verify backup GPT header was relocated cleanly when 2 MiB image was padded to 1 GiB
  if command -v sfdisk >/dev/null 2>&1; then
    EXTRACT_DIR="$WORK_DIR/gcp-extract"
    mkdir -p "$EXTRACT_DIR"
    tar -xzf "$GCP_TAR" -C "$EXTRACT_DIR" disk.raw
    extracted_size=$(stat -c '%s' "$EXTRACT_DIR/disk.raw")
    if (( extracted_size == 1024 * 1024 * 1024 )) && sfdisk --verify "$EXTRACT_DIR/disk.raw" >/dev/null 2>&1; then
      pass "GCP 1 GiB-padded disk.raw passes sfdisk --verify (backup GPT relocated)"
    else
      fail "GCP extracted disk.raw failed 1 GiB alignment or GPT verification (size=$extracted_size)"
    fi
    rm -rf "$EXTRACT_DIR"
  fi

  # Negative test: corrupt .buildinfo sha256 must fail unless --skip-verify
  cp "$RAW_X86" "$WORK_DIR/bad.raw"
  printf 'sha256=0000000000000000000000000000000000000000000000000000000000000000\n' >"$WORK_DIR/bad.raw.buildinfo"
  if "$EXPORT_BIN" --formats raw.zst --fast "$WORK_DIR/bad.raw" >/dev/null 2>&1; then
    fail "omarchy-cloud-export did not reject mismatched .buildinfo sha256"
  else
    pass "omarchy-cloud-export rejects mismatched .buildinfo sha256"
  fi
fi

# 5c. bin/omarchy-cloud-publish-aws --dry-run, negative tests, & Python sparse-block test
AWS_BIN="$REPO_ROOT/bin/omarchy-cloud-publish-aws"
if [[ -x $AWS_BIN ]]; then
  aws_x86=$("$AWS_BIN" --dry-run --region us-east-2 --copy-regions us-west-2 --public "$RAW_X86")
  if grep -q -- "--architecture x86_64" <<<"$aws_x86" &&
     grep -q -- "--boot-mode uefi" <<<"$aws_x86" &&
     grep -q -- "--ena-support" <<<"$aws_x86" &&
     grep -q -- "--imds-support v2.0" <<<"$aws_x86" &&
     grep -q -- "--root-device-name /dev/sda1" <<<"$aws_x86" &&
     grep -q -- "ec2 copy-image" <<<"$aws_x86" &&
     grep -q -- "modify-image-attribute" <<<"$aws_x86" &&
     grep -q -- "OmarchyVersion" <<<"$aws_x86" &&
     grep -q -- "OmarchyCommit" <<<"$aws_x86"; then
    pass "omarchy-cloud-publish-aws --dry-run (x86_64, UEFI, ENA, IMDSv2, copy-regions, public)"
  else
    fail "omarchy-cloud-publish-aws --dry-run (x86_64) missing required flags"
  fi

  aws_arm=$("$AWS_BIN" --dry-run --region us-east-2 --encrypted --kms-key-arn arn:aws:kms:us-east-2:123456789012:key/test --name "Omarchy Tiny [test] 'v1'" "$RAW_ARM")
  if grep -q -- "--architecture arm64" <<<"$aws_arm" &&
     grep -q -- "--boot-mode uefi" <<<"$aws_arm" &&
     grep -q -- "--encrypted" <<<"$aws_arm" &&
     grep -q -- "--kms-key-arn arn:aws:kms:us-east-2:123456789012:key/test" <<<"$aws_arm"; then
    pass "omarchy-cloud-publish-aws --dry-run (aarch64->arm64, encrypted+KMS, special chars in --name)"
  else
    fail "omarchy-cloud-publish-aws --dry-run (aarch64/encrypted) missing expected flags"
  fi

  aws_s3=$("$AWS_BIN" --dry-run --region us-east-2 --upload-method s3-import --s3-bucket test-bucket --encrypted "$RAW_X86")
  if grep -q -- "s3 cp" <<<"$aws_s3" && grep -q -- "ec2 import-snapshot" <<<"$aws_s3" && grep -q -- "--encrypted" <<<"$aws_s3"; then
    pass "omarchy-cloud-publish-aws --dry-run (s3-import fallback + encrypted)"
  else
    fail "omarchy-cloud-publish-aws --dry-run (s3-import) missing expected commands"
  fi

  # Negative tests
  if "$AWS_BIN" --dry-run --region us-east-2 --public --encrypted "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws did not reject --public --encrypted"
  else
    pass "omarchy-cloud-publish-aws rejects --public --encrypted"
  fi

  if "$AWS_BIN" --dry-run --region us-east-2 --upload-method s3-import "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-aws did not reject s3-import without --s3-bucket"
  else
    pass "omarchy-cloud-publish-aws rejects s3-import without --s3-bucket"
  fi

  # Verify embedded Python syntax and sparse block iterator logic
  python3 - "$AWS_BIN" "$WORK_DIR" <<'PYEOF'
import ast, os, re, sys

script_path, work_dir = sys.argv[1:3]
src = open(script_path, "r", encoding="utf-8").read()
blocks = re.findall(r"<<'PYEOF'\n(.*?)\nPYEOF", src, flags=re.S)
assert len(blocks) >= 2, f"expected >=2 embedded Python blocks, found {len(blocks)}"
for idx, blk in enumerate(blocks):
    ast.parse(blk, filename=f"publish-aws-py-{idx}")

# Execute the EBS Direct helper block in an isolated namespace to test iter_nonzero_blocks
ebs_block = [b for b in blocks if "def iter_nonzero_blocks" in b][0]
ns = {}
exec(compile(ebs_block, "ebs_helper", "exec"), ns)

sparse_file = os.path.join(work_dir, "sparse.raw")
bs = ns["BLOCK_SIZE"]
assert bs == 512 * 1024
with open(sparse_file, "wb") as fh:
    fh.truncate(bs * 4)
    fh.seek(0)
    fh.write(b"\xaa" * 16)
    fh.seek(bs * 2 + 100)
    fh.write(b"\xbb" * 32)
got = [(idx, len(data)) for idx, data in ns["iter_nonzero_blocks"](sparse_file)]
assert got == [(0, bs), (2, bs)], f"unexpected sparse blocks: {got}"
PYEOF
  pass "omarchy-cloud-publish-aws embedded Python AST & sparse 512 KiB block iterator verified"
fi

# 5d. bin/omarchy-cloud-publish-gcp --dry-run & negative tests
GCP_BIN="$REPO_ROOT/bin/omarchy-cloud-publish-gcp"
if [[ -x $GCP_BIN && -f ${GCP_TAR:-} ]]; then
  gcp_x86=$("$GCP_BIN" --dry-run --bucket gs://test-omarchy-bucket --project test-proj --public --delete-gcs-object "$GCP_TAR")
  if grep -q -- "--architecture=X86_64" <<<"$gcp_x86" &&
     grep -q -- "--guest-os-features=UEFI_COMPATIBLE,GVNIC,VIRTIO_SCSI_MULTIQUEUE" <<<"$gcp_x86" &&
     grep -q -- "--family=omarchy-tiny-x86-64" <<<"$gcp_x86" &&
     grep -q -- "add-iam-policy-binding" <<<"$gcp_x86" &&
     grep -q -- "storage rm" <<<"$gcp_x86"; then
    pass "omarchy-cloud-publish-gcp --dry-run (x86_64, UEFI+GVNIC+VIRTIO_SCSI, family, public)"
  else
    fail "omarchy-cloud-publish-gcp --dry-run (x86_64) missing expected flags"
  fi

  cp "$GCP_TAR" "$WORK_DIR/omarchy-tiny-cloud-2026.12.16-edge-aarch64-gcp.tar.gz"
  gcp_arm=$("$GCP_BIN" --dry-run --bucket test-omarchy-bucket "$WORK_DIR/omarchy-tiny-cloud-2026.12.16-edge-aarch64-gcp.tar.gz")
  if grep -q -- "--architecture=ARM64" <<<"$gcp_arm" &&
     grep -q -- "--family=omarchy-tiny-arm64" <<<"$gcp_arm"; then
    pass "omarchy-cloud-publish-gcp --dry-run (aarch64 -> ARM64, family omarchy-tiny-arm64)"
  else
    fail "omarchy-cloud-publish-gcp --dry-run (aarch64) missing expected flags"
  fi

  # Negative tests
  if "$GCP_BIN" --dry-run "$GCP_TAR" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-gcp did not require --bucket"
  else
    pass "omarchy-cloud-publish-gcp rejects missing --bucket"
  fi

  if "$GCP_BIN" --dry-run --bucket test-bucket "$RAW_X86" >/dev/null 2>&1; then
    fail "omarchy-cloud-publish-gcp did not reject non-.tar.gz input"
  else
    pass "omarchy-cloud-publish-gcp rejects non-.tar.gz input"
  fi
fi

# 5e. test-cloud-boot.sh --dry-run (x86_64 & aarch64)
BOOT_BIN="$REPO_ROOT/test/cloud/test-cloud-boot.sh"
if [[ -x $BOOT_BIN ]]; then
  boot_x86=$("$BOOT_BIN" --dry-run "$RAW_X86")
  boot_arm=$("$BOOT_BIN" --dry-run "$RAW_ARM")
  if grep -q "qemu-system-x86_64" <<<"$boot_x86" && grep -q "qemu-system-aarch64" <<<"$boot_arm"; then
    pass "test-cloud-boot.sh --dry-run works for x86_64 and aarch64"
  else
    fail "test-cloud-boot.sh --dry-run missing expected QEMU commands"
  fi
fi

# 6. Optional upstream Omarchy cloud-target contract verification
if [[ -n $OMARCHY_DIR ]]; then
  echo "=== 6. Upstream Omarchy cloud-target contract ($OMARCHY_DIR) ==="
  for f in \
    "$OMARCHY_DIR/bin/omarchy-tiny-headless" \
    "$OMARCHY_DIR/default/systemd/user/omarchy-tiny-headless.service" \
    "$OMARCHY_DIR/install/config/cloud.sh" \
    "$OMARCHY_DIR/install/config/ssh-command-path.sh" \
    "$OMARCHY_DIR/install/helpers/image-target.sh" \
    "$OMARCHY_DIR/default/hypr/tiny.lua"; do
    if [[ -f $f ]]; then
      pass "upstream present: ${f#"$OMARCHY_DIR"/}"
    else
      fail "upstream missing: ${f#"$OMARCHY_DIR"/}"
    fi
  done

  assert_not_grep "zero company/user names in upstream cloud files" "$DENY_RE" \
    "$OMARCHY_DIR/bin/omarchy-tiny-headless" \
    "$OMARCHY_DIR/default/systemd/user/omarchy-tiny-headless.service" \
    "$OMARCHY_DIR/install/config/cloud.sh" \
    "$OMARCHY_DIR/install/config/ssh-command-path.sh" \
    "$OMARCHY_DIR/install/helpers/image-target.sh" \
    "$OMARCHY_DIR/default/hypr/tiny.lua"

  assert_grep "upstream image-target.sh supports profile=cloud" 'omarchy_image_is_cloud' "$OMARCHY_DIR/install/helpers/image-target.sh"
  assert_grep "upstream cloud.sh writes /etc/modules-load.d/vkms.conf" 'vkms\.conf' "$OMARCHY_DIR/install/config/cloud.sh"
  assert_grep "upstream cloud.sh enables seatd.service" 'seatd\.service' "$OMARCHY_DIR/install/config/cloud.sh"
  assert_grep "upstream cloud.sh enables omarchy-tiny-headless.service" 'omarchy-tiny-headless\.service' "$OMARCHY_DIR/install/config/cloud.sh"
  assert_grep "upstream ssh-command-path.sh exports /usr/share/omarchy/bin & OMARCHY_PATH" '/usr/share/omarchy/bin' "$OMARCHY_DIR/install/config/ssh-command-path.sh"
  assert_grep "upstream tiny.lua sets Virtual-1 1920x1080@60 scale 1 on vkms" 'Virtual-1.*1920x1080@60' "$OMARCHY_DIR/default/hypr/tiny.lua"
fi

echo "=== Summary: $PASS_COUNT passed, $FAIL_COUNT failed, $SKIP_COUNT skipped ==="
(( FAIL_COUNT == 0 ))
