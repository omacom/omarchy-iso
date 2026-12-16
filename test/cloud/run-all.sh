#!/bin/bash
#
# Entrypoint for the Omarchy Tiny Cloud Image verification suite.
#
# Runs static/hygiene/contract tests unconditionally; when --image is provided,
# also runs read-only disk inspection and (when --boot is passed) full QEMU
# NoCloud end-to-end boot verification.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

IMAGE=""
OMARCHY_DIR=""
RUN_BOOT=0
REQUIRE_SHELLCHECK=0

usage() {
  cat <<'EOF'
Usage: run-all.sh [OPTIONS]

Options:
  --image PATH           Built .raw image to inspect (and optionally boot)
  --boot                 Run QEMU NoCloud boot verification against --image
  --omarchy-dir DIR      Also verify upstream Omarchy cloud-target files in DIR
  --require-shellcheck   Fail if shellcheck is unavailable
  -h, --help             Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  --image)
    [[ $# -ge 2 && -n ${2:-} ]] || { echo "Error: --image requires a path" >&2; exit 1; }
    IMAGE="$2"
    shift 2
    ;;
  --boot)
    RUN_BOOT=1
    shift
    ;;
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

static_args=()
[[ -n $OMARCHY_DIR ]] && static_args+=(--omarchy-dir "$OMARCHY_DIR")
(( REQUIRE_SHELLCHECK == 1 )) && static_args+=(--require-shellcheck)

"$SCRIPT_DIR/test-cloud-static.sh" "${static_args[@]}"

if [[ -n $IMAGE ]]; then
  "$SCRIPT_DIR/test-cloud-inspect.sh" "$IMAGE"
  if (( RUN_BOOT == 1 )); then
    "$SCRIPT_DIR/test-cloud-boot.sh" "$IMAGE"
  fi
elif (( RUN_BOOT == 1 )); then
  echo "Error: --boot requires --image <path.raw>" >&2
  exit 1
fi
