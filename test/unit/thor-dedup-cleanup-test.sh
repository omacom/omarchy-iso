#!/bin/bash
#
# dedup-airootfs.sh cleanup: remove the work directory only after both mounts
# are gone and both loop devices detached; otherwise keep it and say so.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
cleanup_fn=$(sed -n '/^cleanup() {$/,/^}$/p' "$ROOT/builder/dedup-airootfs.sh")
[[ -n $cleanup_fn ]] || { echo "FAIL: dedup-airootfs.sh has no cleanup()" >&2; exit 1; }
cleanup_fn=${cleanup_fn/cleanup() {/cleanup_under_test() {}

fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

run_case() { # name image_umount_rc sfs_umount_rc losetup_rc image_left sfs_left prior_rc
  local name=$1 image_rc=$2 sfs_rc=$3 loop_rc=$4 image_left=$5 sfs_left=$6 prior_rc=${7:-0}
  local dir="$fixture/$name" rc=0
  mkdir -p "$dir/work/image" "$dir/work/sfs"
  (
    work="$dir/work"
    img_loop=/dev/loop0
    sfs_loop=/dev/loop1
    mounted_image=1
    mounted_sfs=1
    mountpoint() {
      local path="${@: -1}"
      case "$path" in
        */image) (( mounted_image )) ;;
        */sfs) (( mounted_sfs )) ;;
        *) return 1 ;;
      esac
    }
    umount() {
      case "$1" in
        */image) mounted_image=$image_left; return "$image_rc" ;;
        */sfs) mounted_sfs=$sfs_left; return "$sfs_rc" ;;
      esac
      return 1
    }
    losetup() { return "$loop_rc"; }
    eval "$cleanup_fn"
    set +e
    (exit "$prior_rc")
    cleanup_under_test
  ) >"$dir/out" 2>"$dir/err" || rc=$?
  echo "$rc" >"$dir/rc"
}

run_case release-ok 0 0 0 0 0 0
[[ ! -e $fixture/release-ok/work ]] || fail "the work directory is kept after a clean release"
[[ ! -s $fixture/release-ok/err ]] || fail "a clean release warns: $(cat "$fixture/release-ok/err")"
[[ $(cat "$fixture/release-ok/rc") == 0 ]] || fail "a clean release changed the exit status to $(cat "$fixture/release-ok/rc")"

run_case umount-fails 1 0 0 1 0 0
[[ -d $fixture/umount-fails/work ]] || fail "the work directory is removed after a failed umount"
grep -Fq 'WARNING: dedup-airootfs' "$fixture/umount-fails/err" || fail "a failed umount is not reported"

run_case losetup-fails 0 0 1 0 0 0
[[ -d $fixture/losetup-fails/work ]] || fail "the work directory is removed after a failed losetup -d"
grep -Fq 'WARNING: dedup-airootfs' "$fixture/losetup-fails/err" || fail "a failed losetup -d is not reported"

run_case still-mounted 0 0 0 1 0 0
[[ -d $fixture/still-mounted/work ]] || fail "the work directory is removed while image/ is still mounted"
grep -Fq 'WARNING: dedup-airootfs' "$fixture/still-mounted/err" || fail "a mount that is still present is not reported"

run_case original-status 0 0 0 0 0 7
[[ ! -e $fixture/original-status/work ]] || fail "the work directory is kept after a clean release with a failing prior command"
[[ $(cat "$fixture/original-status/rc") == 7 ]] || fail "cleanup did not return the original exit status: $(cat "$fixture/original-status/rc")"

echo "dedup cleanup ok"
