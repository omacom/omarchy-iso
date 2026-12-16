#!/bin/bash
# Entrypoint for the Omarchy Tiny Cloud Image verification suite.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
IMAGE="" RUN_BOOT=0 REQUIRE_SHELLCHECK=0

while [[ $# -gt 0 ]]; do
  case "$1" in
  --image) IMAGE="${2:-}"; shift 2 ;;
  --boot) RUN_BOOT=1; shift ;;
  --require-shellcheck) REQUIRE_SHELLCHECK=1; shift ;;
  -h|--help) echo "Usage: run-all.sh [--image PATH] [--boot] [--require-shellcheck]"; exit 0 ;;
  *) echo "Error: unknown option: $1" >&2; exit 1 ;;
  esac
done

static_args=()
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
