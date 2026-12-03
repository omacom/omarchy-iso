#!/bin/bash
#
# Unit tests for bin/omarchy-iso-sign single-file and batch signing.
# Uses a real ephemeral GPG keypair and stubs only the 1Password CLI (`op`)
# so tests verify detached signatures and prove the signing key is read once
# per invocation.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)

pass() {
  printf 'ok - %s\n' "$1"
}

fail() {
  local description="$1"
  local detail="${2:-}"

  [[ -n $detail ]] && printf '%s\n' "$detail" >&2
  printf 'FAIL - %s\n' "$description" >&2
  exit 1
}

work=$(mktemp -d)
cleanup() {
  gpgconf --homedir "$work/keyhome" --kill gpg-agent >/dev/null 2>&1 || :
  rm -rf "$work"
}
trap cleanup EXIT

mkdir -p "$work/keyhome" "$work/stubs" "$work/isos"
chmod 700 "$work/keyhome"

# Generate a throwaway passphrase-less Ed25519 signing keypair.
gpg --batch --homedir "$work/keyhome" --passphrase "" \
  --quick-generate-key "Omarchy Test Signer <test@omarchy.org>" ed25519 sign never >/dev/null 2>&1
gpg --batch --homedir "$work/keyhome" --armor --export-secret-keys >"$work/private.asc"

cat >"$work/stubs/op" <<STUB
#!/bin/bash
set -euo pipefail
printf '%s\n' "\$*" >>"$work/op.calls"
cat "$work/private.asc"
STUB
chmod +x "$work/stubs/op"

printf 'iso-one-payload\n' >"$work/isos/omarchy-a.iso"
printf 'iso-two-payload\n' >"$work/isos/omarchy-b.iso"
printf 'iso-three-payload\n' >"$work/isos/omarchy c.iso"

# 1. Zero arguments must fail with usage.
if PATH="$work/stubs:$PATH" "$ROOT/bin/omarchy-iso-sign" >"$work/out" 2>&1; then
  fail "zero arguments should fail" "$(cat "$work/out")"
fi
grep -q 'usage: omarchy-iso-sign' "$work/out" || fail "missing usage output" "$(cat "$work/out")"
pass "omarchy-iso-sign rejects zero arguments"

# 2. Missing file in a batch must fail before reading the key from 1Password.
rm -f "$work/op.calls" "$work/isos/"*.sig
if PATH="$work/stubs:$PATH" "$ROOT/bin/omarchy-iso-sign" \
  "$work/isos/omarchy-a.iso" "$work/isos/does-not-exist.iso" >"$work/out" 2>&1; then
  fail "missing file in batch should fail" "$(cat "$work/out")"
fi
[[ ! -e $work/op.calls ]] || fail "op should not run when an ISO path is missing" "$(cat "$work/op.calls")"
[[ ! -e $work/isos/omarchy-a.iso.sig ]] || fail "no signature should be written on missing batch input"
grep -Fxq "ISO not found: $work/isos/does-not-exist.iso" "$work/out" \
  || fail "missing-file error should identify the rejected ISO" "$(cat "$work/out")"
pass "omarchy-iso-sign validates every ISO path before calling op"

# 3. Single-file invocation stays backward compatible and verifies cleanly.
rm -f "$work/op.calls" "$work/isos/"*.sig
PATH="$work/stubs:$PATH" "$ROOT/bin/omarchy-iso-sign" "$work/isos/omarchy-a.iso" >"$work/out" 2>&1 \
  || fail "single-file signing failed" "$(cat "$work/out")"
[[ $(wc -l <"$work/op.calls") -eq 1 ]] || fail "expected 1 op call" "$(cat "$work/op.calls")"
gpg --batch --homedir "$work/keyhome" --verify "$work/isos/omarchy-a.iso.sig" "$work/isos/omarchy-a.iso" >/dev/null 2>&1 \
  || fail "single-file signature did not verify"
pass "omarchy-iso-sign signs a single ISO cleanly"

# 4. Multi-file batch reads the signing key once and signs every ISO (including spaces).
rm -f "$work/op.calls" "$work/isos/"*.sig
PATH="$work/stubs:$PATH" "$ROOT/bin/omarchy-iso-sign" \
  "$work/isos/omarchy-a.iso" "$work/isos/omarchy-b.iso" "$work/isos/omarchy c.iso" >"$work/out" 2>&1 \
  || fail "batch signing failed" "$(cat "$work/out")"
[[ $(wc -l <"$work/op.calls") -eq 1 ]] || fail "expected exactly 1 op call for 3 ISOs" "$(cat "$work/op.calls")"
for iso in "$work/isos/omarchy-a.iso" "$work/isos/omarchy-b.iso" "$work/isos/omarchy c.iso"; do
  gpg --batch --homedir "$work/keyhome" --verify "$iso.sig" "$iso" >/dev/null 2>&1 \
    || fail "batch signature did not verify for $iso"
done
pass "omarchy-iso-sign signs multiple ISOs with a single op read"
