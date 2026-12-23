#!/bin/bash
#
# The free-space install writes the root image straight onto the LUKS mapper
# instead of formatting a throwaway btrfs filesystem first. Assert neither
# configurator nor orchestrator/free_space.py runs mkfs.btrfs.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
configurator="$ROOT/configs/airootfs/root/configurator"
free_space="$ROOT/configs/airootfs/usr/share/omarchy-iso/orchestrator/free_space.py"

if grep -qE '\bmkfs\.btrfs\b' < <(grep -vE '^\s*#' "$configurator"); then
  echo "configurator must remain plan-only and not run mkfs.btrfs directly" >&2
  exit 1
fi

[[ -f "$free_space" ]] || { echo "missing ${free_space#"$ROOT/"}" >&2; exit 1; }

python3 - "$free_space" <<'EOF'
import ast
import sys
from pathlib import Path

path = Path(sys.argv[1])
tree = ast.parse(path.read_text(), filename=str(path))
mkfs_lists = []
for node in ast.walk(tree):
    if isinstance(node, (ast.List, ast.Tuple)):
        elems = [
            e.value for e in node.elts
            if isinstance(e, ast.Constant) and isinstance(e.value, str)
        ]
        if elems and elems[0] == "mkfs.btrfs":
            mkfs_lists.append(elems)

if mkfs_lists:
    sys.exit(f"orchestrator/free_space.py must not run a throwaway mkfs.btrfs: {mkfs_lists}")
EOF

echo "ok: free-space install skips throwaway mkfs.btrfs"
