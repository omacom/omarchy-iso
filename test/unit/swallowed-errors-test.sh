#!/bin/bash
#
# Build steps that fail must fail the build, also where nothing looks at their
# exit status: a missing cmp skipped the Try layer's media dedup for days, and
# pacman exits 0 when a scriptlet or a hook fails.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. A command the builder lacks, called where errexit and the log miss it.
export OMARCHY_SWALLOWED_ERRORS=$work/swallowed
: >"$OMARCHY_SWALLOWED_ERRORS"
eval "$(sed -n '/^command_not_found_handle() {$/,/^}$/p; /^fail_on_swallowed_errors() {$/,/^}$/p' "$ROOT/builder/build-iso.sh")"
export -f command_not_found_handle
fail_on_swallowed_errors || fail "a build that missed nothing fails"
cat >"$work/step" <<'EOF'
#!/bin/bash
if omarchy-no-such-command -s a b 2>/dev/null; then echo same; fi
omarchy-no-other-command || true
command -v omarchy-probed-command >/dev/null || true
EOF
bash "$work/step" 2>"$work/err"
grep -q "line 3: omarchy-no-other-command: command not found" "$work/err" || fail "the message lost its place: $(<"$work/err")"
if fail_on_swallowed_errors 2>"$work/err"; then fail "a build that missed commands passes"; fi
grep -q "$work/step: omarchy-no-such-command: command not found" "$work/err" || fail "the silenced command is not named: $(<"$work/err")"
grep -q "omarchy-no-other-command" "$work/err" || fail "the masked command is not named"
! grep -q "omarchy-probed-command" "$work/err" || fail "command -v counts as a call"
rm "$OMARCHY_SWALLOWED_ERRORS"
bash "$work/step" 2>/dev/null
[[ ! -e $OMARCHY_SWALLOWED_ERRORS ]] || fail "the handler writes a file inside a chroot"
check_at=$(grep -nx 'fail_on_swallowed_errors || exit 1' "$ROOT/builder/build-iso.sh" | cut -d: -f1)
out_at=$(grep -n 'dest="/out/' "$ROOT/builder/build-iso.sh" | cut -d: -f1)
[[ -n $check_at && $check_at -lt $out_at ]] || fail "build-iso.sh does not check before it hands over the ISO"
echo "ok - a command the builder lacks fails the build"

# 2. What pacstrap prints and goes on after.
sed "s|/usr/bin/pacstrap|$work/pacstrap|" "$ROOT/builder/pacstrap-shim/pacstrap" >"$work/shim"
cat >"$work/pacstrap" <<'EOF'
#!/bin/bash
[[ $1 == /root ]] || { echo "bad arguments: $*" >&2; exit 2; }
cat "$FAKE_OUTPUT"
exit "${FAKE_STATUS:-0}"
EOF
chmod +x "$work/pacstrap"
export FAKE_OUTPUT=$work/output
run() { printf '%s\n' "$1" >"$FAKE_OUTPUT"; bash "$work/shim" /root base >"$work/out" 2>"$work/err"; }

: >"$OMARCHY_SWALLOWED_ERRORS"
run "installing glibc..." || fail "a clean pacstrap fails: $(<"$work/err")"
grep -qx "installing glibc..." "$work/out" || fail "pacstrap's output is gone"
for line in \
  "error: command failed to execute correctly" \
  "/tmp/alpm_x/.INSTALL: line 3: cmp: command not found" \
  "error: command terminated by signal 9: Killed" \
  "install: invalid group 'lp'" \
  "ERROR: FAT32 EFI system partition not found. Make sure it is mounted or configure ESP_PATH in /etc/default/limine." \
  "==> ERROR: module not found: 'x'"; do
  : >"$OMARCHY_SWALLOWED_ERRORS"
  if run "$line"; then fail "pacstrap passes with: $line"; fi
  if fail_on_swallowed_errors 2>/dev/null; then fail "the build passes where a caller can do without: $line"; fi
  grep -qF -- "$line" "$work/err" || fail "a caller that drops stdout does not see: $line"
done
run "/tmp/alpm_x/.INSTALL: line 6: vercmp: command not found
install: invalid group 'cups'" || fail "a known failure fails the build: $(<"$work/err")"
run "Checking: ERRORS: 0
warning: /etc/x: No such file or directory" || fail "a line that only mentions errors fails the build"
FAKE_STATUS=7 run "error: target not found: x" && fail "pacstrap's own failure is lost"
(( $(FAKE_STATUS=7 bash "$work/shim" /root base >/dev/null 2>&1; echo $?) == 7 )) || fail "pacstrap's exit status is lost"
grep -q '^export PATH="/builder/pacstrap-shim:\$PATH"$' "$ROOT/builder/build-iso.sh" || fail "the shim is not on the build's PATH"
[[ -x $ROOT/builder/pacstrap-shim/pacstrap ]] || fail "the shim is not executable"
: >"$OMARCHY_SWALLOWED_ERRORS"
FAKE_STATUS=7 run "==> ERROR: Failed to install packages to new root" || true
fail_on_swallowed_errors || fail "a pacstrap that failed by itself ends a build that can do without it"
echo "ok - a scriptlet or hook that fails in pacstrap fails the build"

# 3. mkarchiso only warns about a permission for a file that does not exist.
while IFS= read -r path; do
  [[ -e $ROOT/configs/airootfs$path ]] ||
    [[ -e $ROOT/archiso/configs/releng/airootfs$path ]] ||
    grep -rqF "${path%/}" "$ROOT/builder" || fail "profiledef.sh sets permissions on $path, which nothing makes"
done < <(sed -n 's/^[[:space:]]*\["\([^"]*\)"\].*/\1/p' "$ROOT/configs/profiledef.sh")
echo "ok - every path in profiledef.sh exists"

# 4. mksquashfs is told to leave out what it cannot store.
sed "s|/usr/bin/mksquashfs|echo|; s|^  bash .*dedup-airootfs.*|  :|" "$ROOT/builder/mksquashfs-shim/mksquashfs" >"$work/mksquashfs"
mkdir "$work/airootfs"
[[ $(OMARCHY_ROOT_IMAGE=x bash "$work/mksquashfs" "$work/airootfs" out) == *" -xattrs-exclude "*system\\.posix_acl_* ]] ||
  fail "the live root's POSIX ACLs go to mksquashfs"
echo "ok - the live root's POSIX ACLs stay out of mksquashfs"
