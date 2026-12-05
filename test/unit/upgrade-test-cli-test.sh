#!/bin/bash
#
# Guard test/upgrade-test CLI flag parsing and workflow wiring for --secure-boot.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
SCRIPT="$ROOT/test/upgrade-test"
WORKFLOW="$ROOT/.github/workflows/upgrade-test.yml"

fail() { echo "FAIL: $*" >&2; exit 1; }

# Unknown flag must fail with exit 2 and mention unknown option.
rc=0
out=$("$SCRIPT" --no-such-flag 2>&1) || rc=$?
((rc == 2)) || fail "expected exit 2 for unknown flag, got $rc: $out"
grep -q "unknown option: --no-such-flag" <<<"$out" \
  || fail "expected unknown option error, got: $out"

# --secure-boot must be accepted by option parsing (fails only on missing positional args with usage, exit 2).
rc=0
out=$("$SCRIPT" --secure-boot 2>&1) || rc=$?
((rc == 2)) || fail "expected exit 2 for --secure-boot with missing args, got $rc: $out"
! grep -q "unknown option" <<<"$out" \
  || fail "--secure-boot rejected as unknown option: $out"
grep -q "test/upgrade-test \[--secure-boot\]" <<<"$out" \
  || fail "expected usage line for --secure-boot with missing args, got: $out"

# upgrade-test.yml must expose secure_boot input, install swtpm, and forward --secure-boot.
grep -Eq "^ +secure_boot:" "$WORKFLOW" \
  || fail "upgrade-test.yml missing secure_boot workflow_dispatch input"
grep -q "swtpm" "$WORKFLOW" \
  || fail "upgrade-test.yml must install swtpm for --secure-boot runs"
grep -q -- "--secure-boot" "$WORKFLOW" \
  || fail "upgrade-test.yml must pass --secure-boot when secure_boot input is true"

echo "upgrade-test CLI and workflow checks passed"
