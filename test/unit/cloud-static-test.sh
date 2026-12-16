#!/bin/bash
# Run the fast, VM-free Omarchy Tiny Cloud static, shellcheck, hygiene,
# exporter, and mocked publisher contract suite as part of ./test/all.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
exec "$ROOT/test/cloud/test-cloud-static.sh" --require-shellcheck
