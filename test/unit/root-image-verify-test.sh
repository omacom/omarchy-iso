#!/bin/bash
# shellcheck disable=SC2015,SC2016 # ok || fail pairs; literal $ in patterns
#
# omarchy-root-image-verify hashes the root image at boot. When RAM cannot hold
# the image it reads the head with one dd, which leaves it cached, and the rest
# with a second dd iflag=nocache, both into one sha256sum. This runs it on a
# fake medium with the real dd and sha256sum, through a dd shim on PATH that
# logs each call (and can fail one), so the split, the digest and the verdict
# are all checked. The image is random: zeros would hash the same through a
# wrong offset.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
TOOL="$ROOT/configs/airootfs/usr/local/bin/omarchy-root-image-verify"
UNIT="$ROOT/configs/airootfs/etc/systemd/system/omarchy-root-image-verify.service"
PROFILE="$ROOT/configs/profiledef.sh"

fails=0
fail() { echo "FAIL: $*"; fails=1; }
ok() { echo "ok: $*"; }

MIB=1048576
SIZE=$((24 * MIB))
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/medium" "$work/bin"
medium=$work/medium
head -c $SIZE /dev/urandom >"$medium/omarchy-root.sfs"
head -c $MIB /dev/urandom >"$medium/omarchy-layer.aarch64-n1x.tar.zst"
(cd "$medium" && sha256sum omarchy-root.sfs omarchy-layer.aarch64-n1x.tar.zst) >"$work/good.sha256"

# dd: logs its arguments, one call per line, and fails the call whose
# arguments contain DD_FAIL; otherwise the real dd.
real_dd=$(command -v dd)
cat >"$work/bin/dd" <<EOF
#!/bin/bash
echo "\$*" >>"\$WORK/dd"
[[ -n \${DD_FAIL:-} && \$* == *"\$DD_FAIL"* ]] && { echo "dd: read error" >&2; exit 1; }
exec $real_dd "\$@"
EOF
chmod +x "$work/bin/dd"

# run KEEP_KB|none [SUMS] [env...]: runs the tool under a plan whose verify
# line keeps KEEP_KB of the image (no plan file for "none"), with SUMS (the
# good sums file by default) as omarchy-root.sfs.sha256. Leaves rc, out and
# dds (the dd calls, one per line).
run() {
  local keep=$1 sums=${2:-$work/good.sha256}
  shift $(($# < 2 ? $# : 2))
  rm -f "$work/dd" "$work/plan"
  cp "$sums" "$medium/omarchy-root.sfs.sha256"
  [[ $keep == none ]] || printf '# a comment\nwarm 1 %s\nverify %s %s\n' \
    "$medium/omarchy-root.sfs" "$keep" "$medium/omarchy-root.sfs" >"$work/plan"
  rc=0
  out=$(env PATH="$work/bin:$PATH" WORK="$work" OMARCHY_ROOT_IMAGE_DIR="$medium" \
    OMARCHY_CACHE_PLAN="$work/plan" "$@" bash "$TOOL" 2>&1) || rc=$?
  dds=$(cat "$work/dd" 2>/dev/null || true)
}
ndd() { [[ -z $dds ]] && echo 0 || wc -l <<<"$dds"; }

# No plan: one dd reads the whole image, cached, and the digest matches.
run none
[[ $rc == 0 && $out == *"no cache plan"* ]] && ok "no plan: the image verifies" || fail "no plan (rc=$rc): $out"
[[ $(ndd) == 1 && $dds == *"count=$SIZE"* && $dds != *nocache* ]] \
  && ok "no plan: one cached read of the whole image" || fail "no plan reads: $dds"

# A budget that holds the image, exactly or with room: the same single cached
# read, and no claim of keeping part of it.
for keep in $((SIZE / 1024)) $((4 * SIZE / 1024)); do
  run $keep
  [[ $rc == 0 && $(ndd) == 1 && $dds == *"count=$SIZE "* && $dds != *nocache* && $out != *keeping* ]] \
    && ok "an image that fits a $keep KiB budget stays cacheable" || fail "an image that fits $keep KiB (rc=$rc): $out / $dds"
done

# 6 MiB budget (not a multiple of dd's 4 MiB blocks): the head is read cached
# to exactly 6 MiB, the rest uncached from exactly there, and the digest of
# the two together is the image's.
run $((6 * 1024))
[[ $rc == 0 ]] && ok "head and tail hash to the image's digest" || fail "rc=$rc with a 6 MiB budget: $out"
[[ $out == *"keeping the first 6 MiB of the 24 MiB root image"* ]] || fail "no budget line: $out"
head_dd=$(sed -n 1p <<<"$dds") tail_dd=$(sed -n 2p <<<"$dds")
[[ $(ndd) == 2 && $head_dd == *"count=$((6 * MIB))"* && $head_dd == *count_bytes* && $head_dd != *nocache* ]] \
  && ok "the head is read with the page cache" || fail "head read: $dds"
[[ $tail_dd == *"skip=$((6 * MIB))"* && $tail_dd == *skip_bytes* && $tail_dd == *nocache* ]] \
  && ok "the rest is read uncached from the end of the head" || fail "tail read: $dds"

# Budget 0: nothing kept; the whole image is read uncached.
run 0
tail_dd=$(sed -n 2p <<<"$dds")
[[ $rc == 0 && $tail_dd == *nocache* && $tail_dd == *"skip=0 "* ]] && ok "a zero budget reads the whole image uncached" \
  || fail "zero budget (rc=$rc): $dds"

# Only a verify line for this image counts.
printf 'verify 0 %s\nwarm 0 %s\n' "$work/other.sfs" "$medium/omarchy-root.sfs" >"$work/plan.other"
run none "" OMARCHY_CACHE_PLAN="$work/plan.other"
[[ $rc == 0 && $(ndd) == 1 && $dds != *nocache* ]] && ok "no verify line for the image: one cached read" \
  || fail "foreign verify line: $dds"

# flip LINE SUMS: SUMS with the first hex digit of line LINE changed.
flip() { awk -v l="$1" 'NR == l { $0 = (substr($0, 1, 1) == "0" ? "1" : "0") substr($0, 2) } 1' "$2"; }

# Fails closed: a digest that differs, with or without a plan.
flip 1 "$work/good.sha256" >"$work/bad.sha256"
for keep in none $((6 * 1024)); do
  run "$keep" "$work/bad.sha256"
  [[ $rc == 1 && $out == *"did NOT match"* ]] && ok "a corrupt image fails the unit (budget $keep)" \
    || fail "corrupt image (budget $keep) rc=$rc: $out"
done

# Fails closed: a read error in either dd, though sha256sum hashes what it got.
run $((6 * 1024)) "" DD_FAIL=count_bytes
[[ $rc == 1 && $out == *"could not be read"* && $(ndd) == 1 ]] && ok "a failed head read fails the unit" \
  || fail "head read error rc=$rc: $out / $dds"
run $((6 * 1024)) "" DD_FAIL=nocache
[[ $rc == 1 && $out == *"could not be read"* ]] && ok "a failed tail read fails the unit (pipefail)" \
  || fail "tail read error rc=$rc: $out"

# Fails closed: no line, two lines, or a malformed line for the image.
grep -v omarchy-root.sfs "$work/good.sha256" >"$work/noimage.sha256"
cat "$work/good.sha256" "$work/good.sha256" >"$work/twice.sha256"
sed '1s/^\([0-9a-f]*\) /\1x /' "$work/good.sha256" >"$work/malformed.sha256"
for s in noimage twice malformed; do
  run none "$work/$s.sha256"
  [[ $rc == 1 && -z $dds ]] && ok "a sums file with $s image line fails before reading" \
    || fail "$s sums rc=$rc: $out"
done
# sha256sum -b writes "<hash> *name": that is a well-formed line too.
sed 's/  / */' "$work/good.sha256" >"$work/binary.sha256"
run none "$work/binary.sha256"
[[ $rc == 0 ]] && ok "a binary-mode line verifies" || fail "binary-mode line rc=$rc: $out"

# The layers: checked strictly, after the image.
flip 2 "$work/good.sha256" >"$work/badlayer.sha256"
run none "$work/badlayer.sha256"
[[ $rc == 1 && $out == *"omarchy-layer.aarch64-n1x.tar.zst: FAILED"* ]] && ok "a corrupt layer fails the unit" \
  || fail "corrupt layer rc=$rc: $out"
mv "$medium/omarchy-layer.aarch64-n1x.tar.zst" "$work/layer"
run none
[[ $rc == 1 ]] && ok "a missing layer fails the unit" || fail "missing layer rc=$rc: $out"
mv "$work/layer" "$medium/omarchy-layer.aarch64-n1x.tar.zst"
cat "$work/good.sha256" <(echo "zz  omarchy-layer.aarch64-n1x.tar.zst") >"$work/strict.sha256"
run none "$work/strict.sha256"
[[ $rc == 1 ]] && ok "an improperly formatted layer line fails (--strict)" || fail "strict rc=$rc: $out"

# A medium without the image directory fails closed.
rc=0
OMARCHY_ROOT_IMAGE_DIR="$work/missing" bash "$TOOL" >/dev/null 2>&1 || rc=$?
[[ $rc != 0 ]] && ok "a missing image directory fails the unit" || fail "missing directory passed"

grep -qx 'ExecStart=/usr/local/bin/omarchy-root-image-verify' "$UNIT" && ok "the unit runs the script" \
  || fail "the unit does not run omarchy-root-image-verify"
grep -Fq '["/usr/local/bin/omarchy-root-image-verify"]="0:0:755"' "$PROFILE" && ok "profiledef makes it executable" \
  || fail "profiledef.sh has no mode for omarchy-root-image-verify"

exit "$fails"
