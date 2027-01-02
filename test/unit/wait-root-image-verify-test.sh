#!/bin/bash
#
# omarchy-wait-root-image-verify is the single gate before the orchestrator
# partitions or formats a disk (full-disk or free-space). It collects the
# boot-time hasher's verdict, waiting if it is still running and starting it if
# it never did. This drives it with a stubbed systemctl/findmnt/lsblk/journalctl
# and a fake boot medium on PATH, so the wait/verdict logic is checked without
# an ISO.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
HELPER="$ROOT/configs/airootfs/usr/local/bin/omarchy-wait-root-image-verify"

fails=0
check() { # desc, expected_rc, actual_rc, [needle in output], [output]
  local desc=$1 want=$2 got=$3 needle=${4:-} out=${5:-}
  if [[ $got != "$want" ]]; then
    echo "FAIL: $desc (rc want=$want got=$got)"; fails=1; return
  fi
  if [[ -n $needle && $out != *"$needle"* ]]; then
    echo "FAIL: $desc (missing '$needle' in: $out)"; fails=1; return
  fi
  echo "ok: $desc"
}

# A sandbox with a fake boot medium and stub tools on PATH. ACTIVE_SEQ is the
# newline-separated ActiveState values `systemctl show ... ActiveState` returns
# on successive calls (last one repeats); LOADSTATE, START_RC and RESULT (the
# unit's Result property, exit-code unless overridden) tune the rest.
# MIRROR_SEQ, when set, ships the mirror's sums file and gives
# omarchy-mirror-verify.service its own ActiveState sequence (MIRROR_RESULT its
# Result); without it the sandbox is an ISO without the mirror's sums file.
run_helper() { # loadstate, active_seq, start_rc, [result]  ->  sets RC and OUT
  local loadstate=$1 active_seq=$2 start_rc=$3 result=${4:-exit-code}
  local box; box=$(mktemp -d)
  mkdir -p "$box/bin" "$box/medium/arch/x86_64" "$box/sys/block/sdz/queue"
  : >"$box/medium/arch/x86_64/omarchy-root.sfs"
  : >"$box/medium/arch/x86_64/omarchy-root.sfs.b3"

  # WITH_HASHER_PROC=1: a fake hasher (pid 4242) holds the image at pos 512
  # of 1024 bytes. The shim rewrites /proc to the sandbox, so hash_where reads
  # this fixture for stall detection.
  local mainpid=0
  if [[ -n ${WITH_HASHER_PROC:-} ]]; then
    mainpid=4242
    head -c 1024 /dev/zero >"$box/medium/arch/x86_64/omarchy-root.sfs"
    mkdir -p "$box/proc/4242/fd" "$box/proc/4242/fdinfo"
    ln -s "$box/medium/arch/x86_64/omarchy-root.sfs" "$box/proc/4242/fd/7"
    printf 'pos:\t512\nflags:\t0100000\n' >"$box/proc/4242/fdinfo/7"
  fi
  # WITH_LAYER_HASHER=1: past the 1024-byte image, the hasher holds the RTX Spark's
  # 1024-byte platform layer at pos 512.
  if [[ -n ${WITH_LAYER_HASHER:-} ]]; then
    mainpid=4242
    head -c 1024 /dev/zero >"$box/medium/arch/x86_64/omarchy-root.sfs"
    head -c 1024 /dev/zero >"$box/medium/arch/x86_64/omarchy-layer.aarch64-n1x.tar.zst"
    mkdir -p "$box/proc/4242/fd" "$box/proc/4242/fdinfo"
    ln -s "$box/medium/arch/x86_64/omarchy-layer.aarch64-n1x.tar.zst" "$box/proc/4242/fd/7"
    printf 'pos:\t512\nflags:\t0100000\n' >"$box/proc/4242/fdinfo/7"
  fi
  echo "none mq-deadline kyber [bfq]" >"$box/sys/block/sdz/queue/scheduler"
  printf '%s\n' "$active_seq" >"$box/active_seq"
  printf '%s\n' "$loadstate" >"$box/load_seq"
  printf '%s\n' "${MIRROR_SEQ:-inactive}" >"$box/mirror_seq"
  [[ -n ${MIRROR_SEQ:-} ]] && printf '%s\n' "0000  a.pkg.tar.zst" "0000  b.pkg.tar.zst" \
    "0000  linux-t2.pkg.tar.zst" "0000  offline.db.tar.gz" >"$box/sums"
  # WITH_MIRROR_HASHER=1: the mirror hasher (pid 4343) holds a mirror package
  # open at pos 100.
  local mirror_pid=0
  if [[ -n ${WITH_MIRROR_HASHER:-} ]]; then
    mirror_pid=4343
    mkdir -p "$box/mirror" "$box/proc/4343/fd" "$box/proc/4343/fdinfo"
    : >"$box/mirror/linux-t2.pkg.tar.zst"
    ln -s "$box/mirror/linux-t2.pkg.tar.zst" "$box/proc/4343/fd/5"
    printf 'pos:\t100\nflags:\t0100000\n' >"$box/proc/4343/fdinfo/5"
  fi

  cat >"$box/bin/findmnt" <<EOF
#!/bin/bash
echo /dev/sdz1
EOF
  cat >"$box/bin/lsblk" <<EOF
#!/bin/bash
echo sdz
EOF
  # b3sum's summary line reaches the journal JOURNAL_LATE reads late (0:
  # on the first read), as it can on a real system right after the unit fails.
  printf '%s\n' "${JOURNAL_LATE:-0}" >"$box/journal_late"
  cat >"$box/bin/journalctl" <<EOF
#!/bin/bash
[[ \$1 == --sync ]] && exit 0
late=\$(cat "$box/journal_late")
if [[ \$* == *omarchy-mirror-verify* ]]; then
  echo "linux-t2.pkg.tar.zst: FAILED"
  echo "b3sum: WARNING: 1 computed checksum did NOT match"
  exit 0
fi
echo "omarchy-root.sfs: FAILED"
if ((late > 0)); then echo \$((late - 1)) >"$box/journal_late"; exit 0; fi
echo "b3sum: WARNING: 1 computed checksum did NOT match"
EOF
  # systemctl show -p LoadState|ActiveState --value ; systemctl start ...
  cat >"$box/bin/systemctl" <<EOF
#!/bin/bash
box="$box"; start_rc=$start_rc; loadstate="$loadstate"; result="$result"; mainpid=$mainpid
if [[ \$1 == show && \$* == *omarchy-mirror-verify* ]]; then
  case "\$*" in
    *LoadState*)  echo loaded ;;
    *Result*)     echo "${MIRROR_RESULT:-exit-code}" ;;
    *MainPID*)    echo $mirror_pid ;;
    *ActiveState*)
      mapfile -t seq <"\$box/mirror_seq"
      echo "\${seq[0]}"
      if ((\${#seq[@]} > 1)); then printf '%s\n' "\${seq[@]:1}" >"\$box/mirror_seq"; fi
      ;;
  esac
  exit 0
fi
if [[ \$1 == show ]]; then
  case "\$*" in
    *LoadState*)
      mapfile -t seq <"\$box/load_seq"
      echo "\${seq[0]}"
      if ((\${#seq[@]} > 1)); then printf '%s\n' "\${seq[@]:1}" >"\$box/load_seq"; fi
      ;;
    *Result*)     echo "\$result" ;;
    *MainPID*)    echo "\$mainpid" ;;
    *ActiveState*)
      # pop the first remaining line; keep the last forever
      mapfile -t seq <"\$box/active_seq"
      echo "\${seq[0]}"
      if ((\${#seq[@]} > 1)); then printf '%s\n' "\${seq[@]:1}" >"\$box/active_seq"; fi
      ;;
  esac
  exit 0
fi
# START_SLEEP: seconds systemctl start takes to return, as a real start
# waits for the oneshot it starts to exit.
if [[ \$1 == start ]]; then sleep ${START_SLEEP:-0}; exit \$start_rc; fi
exit 0
EOF
  chmod +x "$box"/bin/*

  # Point the helper's hardcoded /run/archiso/bootmnt and /sys at the sandbox
  # by running it through a tiny shim that rewrites those roots.
  local shim="$box/run-helper"
  sed -e "s#/run/archiso/bootmnt#$box/medium#g" \
      -e "s#/sys/block#$box/sys/block#g" \
      -e "s#/proc/#$box/proc/#g" \
      -e "s#/usr/share/omarchy-iso/offline-mirror.b3#$box/sums#g" \
      -e "s#/var/cache/omarchy/mirror/offline#$box/mirror#g" \
      "$HELPER" >"$shim"
  chmod +x "$shim"

  set +e
  OUT=$(PATH="$box/bin:$PATH" OMARCHY_VERIFY_RETRY_SECONDS=0 OMARCHY_VERIFY_STALL_SECONDS="${STALL:-60}" \
    timeout 120 bash "$shim" 2>&1)
  RC=$?
  set -e
  rm -rf "$box"
}

# Already verified before we look: pass, and the scheduler line is emitted.
run_helper loaded "active" 0
check "active unit passes" 0 "$RC" "scheduler: none mq-deadline kyber [bfq]" "$OUT"

# Still hashing, then completes: waits, then passes.
run_helper loaded $'activating\nactivating\nactive' 0
check "waits for a running unit then passes" 0 "$RC" "waiting for" "$OUT"

# Hash failed: corrupt medium, re-flash message leads.
run_helper loaded "failed" 0
check "failed unit is a corrupt medium" 1 "$RC" "install medium is corrupt: re-flash it" "$OUT"

# The failed hash's verdict is in the message even when b3sum's summary
# line reaches the journal after the unit is already reported failed (seen
# in CI under low memory: the message lacked "did NOT match" while the
# journal collected afterwards had it).
JOURNAL_LATE=2 run_helper loaded "failed" 0
check "a late journal still gets the verdict into the message" 1 "$RC" "did NOT match" "$OUT"

# systemctl answering nothing at first is systemd not answering yet (on a dying
# medium systemctl itself is paged in slowly), not a missing unit: ask again.
# Seen in CI: "is not on this live system" on a choked
# medium whose unit then timed out.
run_helper $'\n\nloaded' "failed" 0 timeout
check "empty LoadState answers are retried, not a missing unit" 1 "$RC" "install medium is too slow" "$OUT"
[[ $OUT != *"not on this live system"* ]] && echo "ok: no missing-unit claim after empty answers" ||
  { echo "FAIL: empty answers reported as a missing unit: $OUT"; fails=1; }

# If systemd never answers, say that, not that the unit is missing.
run_helper "" "failed" 0
check "no answer at all is reported as systemd not answering" 1 "$RC" "systemd is not answering" "$OUT"

# Hash hit the size-based TimeoutStartSec: the medium stalls reads. Distinct
# advice -- re-flashing the same stick would not help.
run_helper loaded "failed" 0 timeout
check "timed-out unit is a slow medium" 1 "$RC" "install medium is too slow" "$OUT"

# systemd stops a timed-out unit before it settles into failed, so the wait
# passes through deactivating. Waiting that out is what keeps the slow-medium
# advice: classifying it as terminal answered "did not run" instead.
run_helper loaded $'activating\ndeactivating\ndeactivating\nfailed' 0 timeout
check "a unit still stopping is waited out, not called unrunnable" 1 "$RC" \
  "install medium is too slow" "$OUT"

# A unit the helper has to start itself is watched for a stall too: systemctl
# start waits for the oneshot to exit, so blocking on it would wait out the
# size-based timeout instead (here a start that takes 30 s).
began=$SECONDS
STALL=1 WITH_HASHER_PROC=1 START_SLEEP=30 run_helper loaded $'inactive\nactivating' 0
check "a stall in a unit the helper started is reported" 1 "$RC" "install medium stopped responding" "$OUT"
((SECONDS - began < 15)) && echo "ok: the stall is reported without waiting for systemctl start" ||
  { echo "FAIL: the stall took $((SECONDS - began)) s to report: the wait sat in systemctl start"; fails=1; }

# Inactive while that start is still waiting is its job queued, not a unit
# that will not run.
START_SLEEP=2 run_helper loaded $'inactive\ninactive\nactive' 0
check "a queued start is waited for" 0 "$RC" "" "$OUT"

# Never started and start leaves it inactive: cannot verify.
run_helper loaded "inactive" 0
check "unit that will not run fails" 1 "$RC" "did not run" "$OUT"

# Unit not on this system.
run_helper not-found "inactive" 0
check "missing unit fails" 1 "$RC" "not on this live system" "$OUT"

# --- the package mirror -----------------------------------------------------

# Both verified: pass.
MIRROR_SEQ=active run_helper loaded "active" 0
check "image and mirror verified passes" 0 "$RC" "" "$OUT"

# The mirror is still hashing when the image is done: wait for it too.
MIRROR_SEQ=$'activating\nactivating\nactive' run_helper loaded "active" 0
check "waits for the mirror hash" 0 "$RC" \
  "waiting for omarchy-mirror-verify.service to finish hashing the package mirror" "$OUT"

# A corrupt package fails the gate before any disk is touched, and says which.
MIRROR_SEQ=failed run_helper loaded "active" 0
check "a corrupt mirror package is a corrupt medium" 1 "$RC" "blake3 mismatch on the package mirror" "$OUT"
[[ $OUT == *"linux-t2.pkg.tar.zst: FAILED"* ]] && echo "ok: the failing package is named" ||
  { echo "FAIL: the failing package is not named: $OUT"; fails=1; }

# The mirror's own size-based timeout is a slow medium, like the image's.
MIRROR_SEQ=failed MIRROR_RESULT=timeout run_helper loaded "active" 0
check "a timed-out mirror hash is a slow medium" 1 "$RC" \
  "reading the package mirror did not finish within its size-based timeout" "$OUT"

# A mirror unit that will not run fails the gate: the sums are there to be checked.
MIRROR_SEQ=inactive run_helper loaded "active" 0
check "a mirror unit that will not run fails" 1 "$RC" "cannot verify the package mirror" "$OUT"

# A hasher whose offset stops moving while the install waits on it is a medium
# that stopped answering: say so, rather than wait out the size-based timeout.
# (The fixture's hasher sits at byte 512 for good.)
STALL=1 WITH_HASHER_PROC=1 run_helper loaded "activating" 0
check "a stalled hash is reported" 1 "$RC" "install medium stopped responding" "$OUT"

# A stalled read of the package mirror or platform layer is reported too.
STALL=1 WITH_MIRROR_HASHER=1 MIRROR_SEQ="activating" run_helper loaded "active" 0
check "a stalled read of the package mirror is reported" 1 "$RC" "install medium stopped responding" "$OUT"
STALL=1 WITH_LAYER_HASHER=1 run_helper loaded "activating" 0
check "a stalled read of the platform layer is reported" 1 "$RC" "install medium stopped responding" "$OUT"

# The mirror's verdict comes first: a corrupt package fails the gate before
# the image's verdict is waited for (the image unit here never finishes).
MIRROR_SEQ=failed run_helper loaded "activating" 0
check "a corrupt mirror fails before the image is waited for" 1 "$RC" "blake3 mismatch on the package mirror" "$OUT"

# Mirror verified, image corrupt: the image's verdict.
MIRROR_SEQ=active run_helper loaded "failed" 0
check "a verified mirror and a corrupt image is a corrupt image" 1 "$RC" "blake3 mismatch on the root image" "$OUT"

# --- real ExecStart contract on both verify units ---------------------------
# Run each unit's actual ExecStart body against intact, corrupt, and 0-byte
# checkfiles: b3sum --check exits 0 on an empty file, so the unit must fail
# closed itself, and --no-mmap --num-threads 1 must keep sequential reads intact.
test_verify_unit_exec() {
  local unit_file=$1 work_dir=$2 path_old=$3 path_new=$4 sums_file=$5 target_file=$6 label=$7
  local exec_line stripped cmd body run_body rc out
  exec_line=$(grep -E '^ExecStart=' "$unit_file" || true)
  [[ -n $exec_line ]] || { echo "FAIL: $label missing ExecStart"; fails=1; return; }
  stripped=${exec_line//\$\$/}
  [[ $stripped != *\$* ]] || { echo "FAIL: $label ExecStart has unescaped \$: $exec_line"; fails=1; return; }
  cmd=${exec_line#ExecStart=}
  cmd=${cmd//\$\$/\$}
  [[ $cmd == "/bin/sh -c '"*"'" ]] || { echo "FAIL: $label ExecStart must wrap /bin/sh -c: $cmd"; fails=1; return; }
  body=${cmd#"/bin/sh -c '"}
  body=${body%"'"}
  [[ $body == *"exec /usr/bin/b3sum --no-mmap --num-threads 1 --check --quiet "* ]] ||
    { echo "FAIL: $label ExecStart must exec single-threaded non-mmap b3sum: $body"; fails=1; return; }
  run_body=${body//"$path_old"/"$path_new"}

  set +e
  out=$(cd "$work_dir" && /bin/sh -c "$run_body" 2>&1); rc=$?
  set -e
  check "$label ExecStart passes on intact file" 0 "$rc" "" "$out"

  printf 'corrupt\n' >"$target_file"
  set +e
  out=$(cd "$work_dir" && /bin/sh -c "$run_body" 2>&1); rc=$?
  set -e
  check "$label ExecStart fails on corrupt file" 1 "$rc" "did NOT match" "$out"

  : >"$sums_file"
  set +e
  out=$(cd "$work_dir" && /bin/sh -c "$run_body" 2>&1); rc=$?
  set -e
  check "$label ExecStart fails closed on empty checksum file" 1 "$rc" "" "$out"
}

exec_box=$(mktemp -d)
trap 'rm -rf "$exec_box"' EXIT
mkdir -p "$exec_box/medium/arch/$(uname -m)" "$exec_box/mirror" "$exec_box/sums"
printf 'root-image-bytes\n' >"$exec_box/medium/arch/$(uname -m)/omarchy-root.sfs"
(cd "$exec_box/medium/arch/$(uname -m)" && b3sum omarchy-root.sfs >omarchy-root.sfs.b3)
test_verify_unit_exec \
  "$ROOT/configs/airootfs/etc/systemd/system/omarchy-root-image-verify.service" \
  "$exec_box" \
  "/run/archiso/bootmnt" "$exec_box/medium" \
  "$exec_box/medium/arch/$(uname -m)/omarchy-root.sfs.b3" \
  "$exec_box/medium/arch/$(uname -m)/omarchy-root.sfs" \
  "omarchy-root-image-verify.service"

printf 'mirror-pkg-bytes\n' >"$exec_box/mirror/foo.pkg.tar.zst"
(cd "$exec_box/mirror" && b3sum foo.pkg.tar.zst >"$exec_box/sums/offline-mirror.b3")
test_verify_unit_exec \
  "$ROOT/configs/airootfs/etc/systemd/system/omarchy-mirror-verify.service" \
  "$exec_box/mirror" \
  "/usr/share/omarchy-iso/offline-mirror.b3" "$exec_box/sums/offline-mirror.b3" \
  "$exec_box/sums/offline-mirror.b3" \
  "$exec_box/mirror/foo.pkg.tar.zst" \
  "omarchy-mirror-verify.service"
rm -rf "$exec_box"

[[ $fails -eq 0 ]] && echo "ok: omarchy-wait-root-image-verify gate behaves"
exit "$fails"
