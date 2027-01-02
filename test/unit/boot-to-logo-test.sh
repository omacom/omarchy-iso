#!/bin/bash
#
# Live boot-to-logo optimizations:
# - omarchy-greeter-ready.service holds medium verification until the greeter
#   draws its logo (or a non-interactive boot starts), with a bounded fallback.
# - /root/.zprofile skips /etc/zsh/zshrc (grml-zsh-config + compinit) on tty1
#   autologin while keeping /root/.zlogin and full zsh on other VTs / SSH.
# - build-iso.sh drops unused iwd.service, ModemManager.service, and
#   pacman-init.service from live
#   multi-user.target.wants.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
WAIT_TOOL="$ROOT/configs/airootfs/usr/local/bin/omarchy-wait-greeter-ready"
GATE_UNIT="$ROOT/configs/airootfs/etc/systemd/system/omarchy-greeter-ready.service"
GATE_WANTED="$ROOT/configs/airootfs/etc/systemd/system/multi-user.target.wants/omarchy-greeter-ready.service"
MIRROR_UNIT="$ROOT/configs/airootfs/etc/systemd/system/omarchy-mirror-verify.service"
IMAGE_UNIT="$ROOT/configs/airootfs/etc/systemd/system/omarchy-root-image-verify.service"
ZPROFILE="$ROOT/configs/airootfs/root/.zprofile"
AUTO="$ROOT/configs/airootfs/root/.automated_script.sh"
BUILD_ISO="$ROOT/builder/build-iso.sh"

fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. Unit wiring and profiledef permissions
[[ -x $WAIT_TOOL ]] || fail "omarchy-wait-greeter-ready missing or not executable"
[[ -f $GATE_UNIT ]] || fail "omarchy-greeter-ready.service missing"
[[ -L $GATE_WANTED && $(readlink "$GATE_WANTED") == ../omarchy-greeter-ready.service ]] \
  || fail "omarchy-greeter-ready.service not enabled in multi-user.target.wants"
grep -q '"/usr/local/bin/omarchy-wait-greeter-ready"\]="0:0:755"' "$ROOT/configs/profiledef.sh" \
  || fail "omarchy-wait-greeter-ready not registered in profiledef.sh"
LUKS_UNIT="$ROOT/configs/airootfs/etc/systemd/system/omarchy-luks-calibrate.service"
KEYRING_UNIT="$ROOT/configs/airootfs/etc/systemd/system/omarchy-target-keyring-early.service"
grep -q '^Before=omarchy-luks-calibrate\.service omarchy-mirror-verify\.service omarchy-root-image-verify\.service$' "$GATE_UNIT" \
  || fail "omarchy-greeter-ready.service must order before calibration and verify units"
grep -q '^Type=oneshot$' "$LUKS_UNIT" \
  || fail "omarchy-luks-calibrate.service must be Type=oneshot so downstream units wait for calibration to exit"
grep -q '^RemainAfterExit=' "$LUKS_UNIT" \
  && fail "omarchy-luks-calibrate.service must not set RemainAfterExit (wait helpers check inactive state)"
grep -q '^After=omarchy-greeter-ready\.service$' "$LUKS_UNIT" \
  || fail "omarchy-luks-calibrate.service must run immediately after omarchy-greeter-ready.service"
GEN="$ROOT/configs/airootfs/etc/systemd/system-generators/omarchy-luks-calibrate-order"
[[ -x $GEN ]] || fail "omarchy-luks-calibrate-order generator missing or not executable"
grep -q '"/etc/systemd/system-generators/omarchy-luks-calibrate-order"\]="0:0:755"' "$ROOT/configs/profiledef.sh" \
  || fail "omarchy-luks-calibrate-order not registered in profiledef.sh"
grep -q '^Before=.*verify\.service' "$LUKS_UNIT" \
  && fail "omarchy-luks-calibrate.service must not unconditionally block verify units"
grep -q '^After=omarchy-greeter-ready\.service$' "$MIRROR_UNIT" \
  || fail "omarchy-mirror-verify.service must order after greeter-ready"

# 1a. Mirror verify drops the duplicate airootfs.sfs backing page cache once
# hashing succeeds, leaving the decompressed mirror warm in squashfs without
# wasting ~1.2 GiB of RAM that forces LUKS Argon2id to evict omarchy-root.sfs.
post_line=$(grep -E '^ExecStartPost=-.*airootfs\.sfs' "$MIRROR_UNIT" || true)
[[ -n $post_line ]] || fail "omarchy-mirror-verify.service missing ExecStartPost=- to drop airootfs.sfs cache"
# Every $ in a systemd Exec* line must be escaped as $$ so systemd does not expand it.
stripped=${post_line//\$\$/}
[[ $stripped != *\$* ]] || fail "omarchy-mirror-verify.service ExecStartPost has unescaped \$: $post_line"
post_cmd=${post_line#ExecStartPost=-}
post_cmd=${post_cmd//\$\$/\$}
[[ $post_cmd == "/bin/sh -c '"*"'" ]] \
  || fail "omarchy-mirror-verify.service ExecStartPost must wrap a single-quoted /bin/sh -c body: $post_cmd"
post_body=${post_cmd#"/bin/sh -c '"}
post_body=${post_body%"'"}
mkdir -p "$fixture/fadvise-bootmnt/arch/$(uname -m)" "$fixture/fadvise-bin"
expected_sfs="$fixture/fadvise-bootmnt/arch/$(uname -m)/airootfs.sfs"
: >"$expected_sfs"
cat >"$fixture/fadvise-bin/fadvise" <<EOF
#!/bin/sh
printf '%s\n' "\$@" >"$fixture/fadvise-args"
EOF
chmod +x "$fixture/fadvise-bin/fadvise"
run_body=${post_body//\/run\/archiso\/bootmnt/$fixture/fadvise-bootmnt}
run_body=${run_body//\/usr\/bin\/fadvise/"\"$fixture/fadvise-bin/fadvise\""}
/bin/sh -c "$run_body" || fail "ExecStartPost failed when airootfs.sfs exists"
[[ -f $fixture/fadvise-args ]] || fail "ExecStartPost did not invoke fadvise on airootfs.sfs"
[[ $(cat "$fixture/fadvise-args") == $'-a\ndontneed\n'"$expected_sfs" ]] \
  || fail "ExecStartPost invoked fadvise with unexpected argv: $(paste -sd" " "$fixture/fadvise-args")"
rm -f "$expected_sfs" "$fixture/fadvise-args"
/bin/sh -c "$run_body" || fail "ExecStartPost failed when airootfs.sfs is absent (copytoram/PXE)"
[[ ! -e $fixture/fadvise-args ]] || fail "ExecStartPost invoked fadvise when airootfs.sfs is absent"

# It drops the mirror as well when the root image would not leave Argon2id its
# headroom, and keeps it where both fit.
post_line=$(grep -E '^ExecStartPost=-.*omarchy-root\.sfs' "$MIRROR_UNIT" || true)
stripped=${post_line//\$\$/}
[[ -n $post_line && $stripped != *\$* ]] || fail "omarchy-mirror-verify.service must drop the mirror cache on small machines, with every \$ escaped: $post_line"
post_body=${post_line#"ExecStartPost=-/bin/sh -c '"}
post_body=${post_body%"'"}
post_body=${post_body//\$\$/\$}
post_body=${post_body//%%/%}
run_body=${post_body//\/run\/archiso\/bootmnt/$fixture/fadvise-bootmnt}
run_body=${run_body//\/usr\/bin\/fadvise/"\"$fixture/fadvise-bin/fadvise\""}
run_body=${run_body//\/proc\/meminfo/$fixture/fadvise-meminfo}
mkdir -p "$fixture/fadvise-mirror"
: >"$fixture/fadvise-mirror/linux.pkg.tar.zst"
truncate -s 4G "$fixture/fadvise-bootmnt/arch/$(uname -m)/omarchy-root.sfs"
drops_mirror_with() {
  rm -f "$fixture/fadvise-args"
  printf 'MemTotal: 99999999 kB\nMemFree: %s kB\n' $(($1 * 1024)) >"$fixture/fadvise-meminfo"
  (cd "$fixture/fadvise-mirror" && /bin/sh -c "$run_body") || fail "dropping the mirror cache failed with $1 MiB free"
  [[ -f $fixture/fadvise-args ]]
}
drops_mirror_with 5400 || fail "mirror cache kept although the root image leaves only 1304 MiB free"
[[ $(tail -n 1 "$fixture/fadvise-args") == linux.pkg.tar.zst ]] || fail "dropped something else than the mirror packages"
! drops_mirror_with 5600 || fail "mirror cache dropped although the root image leaves 1504 MiB free"
rm -f "$fixture/fadvise-bootmnt/arch/$(uname -m)/omarchy-root.sfs"
! drops_mirror_with 100 || fail "mirror cache dropped without a root image on the medium"

grep -q '^After=omarchy-greeter-ready\.service$' "$IMAGE_UNIT" \
  || fail "omarchy-root-image-verify.service must order after greeter-ready"

# 1b. Generator serializes small/SMT/VM hosts and overlaps bare-metal >=6 cores & >=11 GiB RAM
make_topo() {
  local dir=$1 online_spec=$2; shift 2
  mkdir -p "$dir"
  printf "%s\n" "$online_spec" >"$dir/online"
  while (($#)); do
    local cpu=$1 sib=$2; shift 2
    mkdir -p "$dir/cpu$cpu/topology"
    printf "%s\n" "$sib" >"$dir/cpu$cpu/topology/core_cpus_list"
  done
}
run_gen() {
  local name=$1 topo=$2 mem_kb=$3 virt=$4 expect=$5
  local out="$fixture/gen-$name" mem="$fixture/mem-$name"
  mkdir -p "$out"
  printf "MemTotal: %s kB\n" "$mem_kb" >"$mem"
  OMARCHY_CPU_SYSFS_DIR="$topo" OMARCHY_MEMINFO="$mem" OMARCHY_DETECT_VIRT="$virt" "$GEN" "$out"
  local dropin="$out/omarchy-luks-calibrate.service.d/10-serialize-verify.conf"
  if [[ $expect == serialize ]]; then
    [[ -f $dropin ]] || fail "$name: expected serialize drop-in"
    grep -q '^Before=omarchy-mirror-verify\.service omarchy-root-image-verify\.service$' "$dropin" \
      || fail "$name: drop-in missing Before= verify units"
  else
    [[ ! -e $dropin ]] || fail "$name: expected overlap (no drop-in)"
  fi
}
cat >"$fixture/virt-none" <<'EOF'
#!/bin/sh
echo none
exit 1
EOF
cat >"$fixture/virt-kvm" <<'EOF'
#!/bin/sh
echo kvm
exit 0
EOF
cat >"$fixture/virt-err" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$fixture/virt-none" "$fixture/virt-kvm" "$fixture/virt-err"

# 4-core/8-thread SMT bare-metal with 16 GiB RAM -> serialize (only 4 physical cores)
make_topo "$fixture/topo-4c8t" "0-7" 0 0,4 1 1,5 2 2,6 3 3,7 4 0,4 5 1,5 6 2,6 7 3,7
run_gen 4c8t-16g "$fixture/topo-4c8t" $((15500 * 1024)) "$fixture/virt-none" serialize
# 6 physical cores bare-metal with 8 GiB RAM -> serialize (< 11 GiB RAM)
make_topo "$fixture/topo-6c" "0-5" 0 0 1 1 2 2 3 3 4 4 5 5
run_gen 6c-8g "$fixture/topo-6c" $((7800 * 1024)) "$fixture/virt-none" serialize
# 6 physical cores with one core offline ("0-4") -> 5 online cores -> serialize
make_topo "$fixture/topo-6c-1off" "0-4" 0 0 1 1 2 2 3 3 4 4 5 5
run_gen 6c-1off-16g "$fixture/topo-6c-1off" $((15500 * 1024)) "$fixture/virt-none" serialize
# 6 physical cores bare-metal with nominal 12 GiB RAM -> overlap
run_gen 6c-12g "$fixture/topo-6c" $((11500 * 1024)) "$fixture/virt-none" overlap
# Virtualized guest -> serialize even with 6 cores & 12 GiB
run_gen vm-6c-12g "$fixture/topo-6c" $((11500 * 1024)) "$fixture/virt-kvm" serialize
# Failing or missing detect-virt probe fails closed -> serialize
run_gen virterr-6c-12g "$fixture/topo-6c" $((11500 * 1024)) "$fixture/virt-err" serialize
run_gen virtmiss-6c-12g "$fixture/topo-6c" $((11500 * 1024)) "$fixture/no-such-virt-bin" serialize
# thread_siblings_list fallback (older kernels without core_cpus_list) -> overlap on 6c/12g bare metal
mkdir -p "$fixture/topo-fallback"
printf "0-5\n" >"$fixture/topo-fallback/online"
for c in 0 1 2 3 4 5; do
  mkdir -p "$fixture/topo-fallback/cpu$c/topology"
  printf "%s\n" "$c" >"$fixture/topo-fallback/cpu$c/topology/thread_siblings_list"
done
run_gen fallback-6c-12g "$fixture/topo-fallback" $((11500 * 1024)) "$fixture/virt-none" overlap
# Missing topology / missing online mask fails closed -> serialize
run_gen missing-topo "$fixture/topo-missing" $((31600 * 1024)) "$fixture/virt-none" serialize
grep -q '^After=omarchy-luks-calibrate\.service$' "$KEYRING_UNIT" \
  || fail "omarchy-target-keyring-early.service should overlap USB verification once luks-calibrate finishes"

# 2. Immediate exit when marker already exists
marker="$fixture/already-ready"
echo "4.21" >"$marker"
OMARCHY_GREETER_READY_FILE="$marker" OMARCHY_GREETER_READY_TIMEOUT=5 "$WAIT_TOOL" \
  || fail "wait tool failed when marker already existed"

# 3. Unblocks promptly once marker appears asynchronously
async_marker="$fixture/async-ready"
(sleep 0.15; echo "5.00" >"$async_marker") &
writer=$!
OMARCHY_GREETER_READY_FILE="$async_marker" OMARCHY_GREETER_READY_TIMEOUT=5 OMARCHY_GREETER_READY_POLL=0.02 \
  "$WAIT_TOOL" || fail "wait tool failed waiting for async marker"
wait "$writer"
[[ -f $async_marker ]] || fail "wait tool exited before async marker appeared"

# 4. Falls through cleanly on timeout (headless / broken-VT fallback)
missing_marker="$fixture/never-ready"
OMARCHY_GREETER_READY_FILE="$missing_marker" OMARCHY_GREETER_READY_TIMEOUT=1 OMARCHY_GREETER_READY_POLL=0.05 \
  "$WAIT_TOOL" || fail "wait tool failed instead of falling through on timeout"

# 5. Non-interactive paths in .automated_script.sh release the gate
grep -q 'signal_greeter_ready' "$AUTO" || fail ".automated_script.sh never signals greeter-ready"
(( $(grep -c 'signal_greeter_ready$' "$AUTO") >= 3 )) \
  || fail ".automated_script.sh must release greeter-ready on recovery, oem, and cidata paths"

# 6. /root/.zprofile skips global rcs only on /dev/tty1 login
[[ -f $ZPROFILE ]] || fail "configs/airootfs/root/.zprofile missing"
grep -q '== /dev/tty1' "$ZPROFILE" || fail ".zprofile does not scope NO_GLOBAL_RCS to /dev/tty1"
grep -q 'setopt NO_GLOBAL_RCS' "$ZPROFILE" || fail ".zprofile does not set NO_GLOBAL_RCS"

# 7. build-iso.sh drops iwd.service, ModemManager.service, and pacman-init.service from live boot
grep -q 'multi-user\.target\.wants/iwd\.service' "$BUILD_ISO" \
  || fail "build-iso.sh does not remove iwd.service from live multi-user.target.wants"
grep -q 'multi-user\.target\.wants/ModemManager\.service' "$BUILD_ISO" \
  || fail "build-iso.sh does not remove ModemManager.service from live multi-user.target.wants"
grep -q 'multi-user\.target\.wants/pacman-init\.service' "$BUILD_ISO" \
  || fail "build-iso.sh does not remove pacman-init.service from live multi-user.target.wants"

echo "ok - live boot-to-logo optimizations verified"
