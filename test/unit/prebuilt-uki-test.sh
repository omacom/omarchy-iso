#!/bin/bash
#
# The UKI that builder/build-root-image.sh pre-builds into the root image boots
# every machine that keeps the defaults, so it must stay small enough for the
# boot loader to place: Limine boots a UKI as an EFI chainload and needs one
# contiguous block below 4 GiB for it, and a ~250 MB UKI panics with "High
# memory allocator: Out of memory" on some laptops (omacom/omarchy#5980), the
# same failure class as GRUB with the 241 MiB live initramfs (#128).

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
builder="$ROOT/builder/build-root-image.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# The UKI is built with autodetect skipped, for no machine in particular. The
# kms hook would then add every DRM driver's firmware (nouveau's GSP firmware
# alone is ~110 MB); without it the LUKS prompt draws on the firmware
# framebuffer (simpledrm), and the installed system's own rebuilds, which
# autodetect, keep kms.
hooks=$(sed -n '/<<'"'"'CONF'"'"'$/,/^CONF$/p' "$builder" | sed -n 's/^HOOKS=(\(.*\))$/\1/p')
[[ -n $hooks ]] || fail "no HOOKS line in the legacy Plymouth pre-built UKI config"
grep -q -- '-S autodetect' "$builder" || fail "the pre-built UKI no longer skips autodetect; revisit this test"
[[ " $hooks " != *" kms "* ]] || fail "the legacy Plymouth pre-built UKI config keeps kms without autodetect: $hooks"
echo "ok - the legacy Plymouth pre-built UKI leaves out kms, and splash derivation strips it (verified below)"

# And whatever goes into it, a UKI over the limit stops the build.
eval "$(sed -n '/^prebuilt_uki_size_ok() {$/,/^}$/p' "$builder")"
declare -F prebuilt_uki_size_ok >/dev/null || fail "the builder has no prebuilt_uki_size_ok"
truncate -s 96M "$work/small.efi"
truncate -s 129M "$work/big.efi"
truncate -s 180M "$work/arm.efi"
truncate -s 257M "$work/arm-big.efi"
check_uki_size_for() {
  local arch=$1 file=$2
  # shellcheck disable=SC2329 # invoked indirectly by prebuilt_uki_size_ok
  (uname() { echo "$arch"; }; prebuilt_uki_size_ok "$file")
}
check_uki_size_for x86_64 "$work/small.efi" >/dev/null 2>&1 || fail "a 96 MiB x86_64 UKI is refused"
if check_uki_size_for x86_64 "$work/big.efi" >/dev/null 2>"$work/err"; then fail "a 129 MiB x86_64 UKI is accepted"; fi
grep -q "over the" "$work/err" || fail "the refusal does not say why: $(cat "$work/err")"
check_uki_size_for aarch64 "$work/arm.efi" >/dev/null 2>&1 || fail "a 180 MiB aarch64 UKI is refused"
if check_uki_size_for aarch64 "$work/arm-big.efi" >/dev/null 2>&1; then fail "a 257 MiB aarch64 UKI is accepted"; fi
if check_uki_size_for x86_64 "$work/missing.efi" >/dev/null 2>&1; then fail "a missing UKI is accepted"; fi
echo "ok - pre-built UKI size ceilings (128 MiB x86_64, 256 MiB aarch64) stop oversized or missing builds"

# The RTX Spark UKI is built with the MODULES lines omarchy's n1x.sh writes, read out
# of its heredocs and normalized the way the installer reads the target's
# (_initramfs_module_lines), or no RTX Spark would ever match it.
eval "$(sed -n '/^n1x_module_lines() {$/,/^}$/p' "$builder")"
declare -F n1x_module_lines >/dev/null || fail "the builder has no n1x_module_lines"
cat >"$work/n1x.sh" <<'SCRIPT'
cat > /etc/mkinitcpio.conf.d/omarchy-n1x-input.conf <<'CONF'
MODULES+=(i2c_mt65xx   i2c_hid_acpi)
CONF
if true; then
  cat > /etc/mkinitcpio.conf.d/nvidia.conf <<'CONF'
MODULES+=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)
CONF
fi
# MODULES+=(commented out)
SCRIPT
[[ $(n1x_module_lines "$work/n1x.sh" | paste -sd '|') == "MODULES+=(i2c_mt65xx i2c_hid_acpi)|MODULES+=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)" ]] ||
  fail "n1x_module_lines read: $(n1x_module_lines "$work/n1x.sh" | paste -sd '|')"
echo "ok - the RTX Spark UKI takes its modules from n1x.sh, as the installer will read them"


# Snapdragon ISOs install only Snapdragon laptops, so they build the Qualcomm
# pre-built UKI and skip the unused generic UKI, while ordinary builds still
# invoke mkinitcpio. Images with Omarchy's boot splash get busybox pre-built
# UKIs (generic, RTX Spark, and Qualcomm) alongside the RTX Spark layer.
eval "$(sed -n '/^derive_splash_uki_config() {$/,/^}$/p' "$builder")"
eval "$(sed -n '/^run_generic_uki_mkinitcpio() {$/,/^}$/p' "$builder")"
eval "$(sed -n '/^record_uki_initrd_mods() {$/,/^}$/p' "$builder")"
eval "$(sed -n '/^_write_overlay_env() {$/,/^}$/p' "$builder")"
eval "$(sed -n '/^_run_in_image_overlay() {$/,/^}$/p' "$builder")"
eval "$(sed -n '/^_with_image_overlay() {$/,/^}$/p' "$builder")"
eval "$(sed -n '/^with_image_overlay() {$/,/^}$/p' "$builder")"
declare -F derive_splash_uki_config >/dev/null || fail "the builder has no derive_splash_uki_config"
declare -F run_generic_uki_mkinitcpio >/dev/null || fail "the builder has no run_generic_uki_mkinitcpio"

splash_gate=$(awk '
  !in_block && /^  prebuilt_ukis=1$/ { in_block = 1 }
  in_block { print; if (/^  if \(\( ! splash_uki \)\); then/) cleanup = 1; if (cleanup && /^  fi$/) exit }
' "$builder")
[[ $splash_gate == *omarchy-splash* ]] || fail "could not extract the boot splash's pre-built UKI gate"
uki_launches=$(awk '
  !in_block && /^  uki_tmp=""$/ { in_block = 1 }
  in_block { print; if (/^  fi$/) exit }
' "$builder")
[[ $uki_launches == *build_generic_uki_in* ]] || fail "could not extract the parallel pre-built UKI launches"
uki_branch=$(awk '
  !in_block && /^  if \(\( ! \$\{prebuilt_async:-0\} && ! prebuilt_ukis \)\); then$/ { in_block = 1 }
  in_block { print; if (/^  n1x_script=/) n1x = 1; if (n1x && /^  fi$/) exit }
' "$builder")
[[ $uki_branch == *build_n1x_prebuilt_uki* ]] || fail "could not extract the OMARCHY_SNAPDRAGON and RTX Spark pre-built UKI branches"

# run_uki_build <name> <splash: 1 or ""> <snapdragon: 1 or ""> <parallel: 1 or 0> [cix: 1 or ""]
# runs those steps in the builder's order on an aarch64 host with n1x.sh. Each
# builder it starts writes its name to $work/calls-<name>.
run_uki_build() {
  # One local each: within one, a later name still sees the caller's value.
  local name=$1
  local splash=$2
  local snapdragon=$3
  local parallel=$4
  local cix=${5:-}
  local root="$work/root-$name" log="$work/chroot-$name.log" calls="$work/calls-$name"
  mkdir -p "$root/var/lib/omarchy-iso" "$root/etc/kernel" "$root/usr/lib/initcpio/install" \
    "$root/usr/share/omarchy/install/hardware"
  # What the parallel launches copy out of the image, and the RTX Spark script.
  touch "$root"/etc/{mkinitcpio-prebuilt-uki.conf,kernel/cmdline.prebuilt-uki} \
    "$root/usr/share/omarchy/install/hardware/n1x.sh"
  if [[ $splash == "1" ]]; then
    install -D /dev/null "$root/etc/initcpio/install/omarchy-splash"
    install -Dm0755 /dev/stdin "$root/usr/share/omarchy/default/splash/layouts" <<'LAY'
#!/bin/bash
exit 0
LAY
  elif [[ $splash == "missing-layouts" ]]; then
    install -D /dev/null "$root/etc/initcpio/install/omarchy-splash"
    touch "$root/etc/vconsole.conf.prebuilt-uki" "$root/usr/lib/initcpio/install/omarchy-vconsole-room"
    printf 'stale' >"$root/var/lib/omarchy-iso/prebuilt-uki.efi"
  else
    touch "$root/etc/vconsole.conf.prebuilt-uki" "$root/usr/lib/initcpio/install/omarchy-vconsole-room"
    printf 'stale' >"$root/var/lib/omarchy-iso/prebuilt-uki.efi"
  fi
  : >"$calls"
  rm -f "$log"
  # shellcheck disable=SC2034 # read by the builder's steps run through eval
  (
    image_kver="7.3.6-2-omarchy"
    OMARCHY_SNAPDRAGON=$snapdragon
    OMARCHY_CIX=$cix
    OMARCHY_FAST_COMPRESSION=
    prebuilt_async=$parallel
    uname() { echo aarch64; }
    local target=$root/var/lib/omarchy/image/target
    if [[ $name == splash-existing ]]; then
      mkdir -p "${target%/*}"
      printf 'format=1\nplatform=aarch64-n1x\n' >"$target"
    fi
    derive_splash_uki_config() {
      local target=$1/var/lib/omarchy/image/target
      if [[ $name == splash-ordinary-* ]]; then
        # A Mac builder would otherwise select its own systemd/Plymouth hooks.
        [[ -f $target && $(<"$target") == $'format=1\nplatform=aarch64' ]] || return 1
        (( (8#$(stat -c %a "$target") & 022) == 0 )) || return 1
        (( (8#$(stat -c %a "${target%/*}") & 022) == 0 )) || return 1
      elif [[ $name == splash-existing ]]; then
        [[ $(<"$target") == $'format=1\nplatform=aarch64-n1x' ]] || return 1
      else
        [[ ! -e $target ]] || return 1
      fi
      cat <<'CFG'
MODULES=(thunderbolt)
BINARIES=()
FILES=()
HOOKS=(base udev omarchy-splash keyboard microcode modconf keymap consolefont block encrypt filesystems fsck omarchy-snapshot-overlay omarchy-restore)
CFG
    }
    arch-chroot() {
      if [[ ${2:-} == "/usr/share/omarchy/default/splash/layouts" ]]; then
        return 0
      fi
      if [[ ${2:-} == "lsinitcpio" ]]; then
        printf 'usr/lib/modules/7.3.6-2-omarchy/kernel/drivers/bcma/bcma.ko.zst\n'
        return 0
      fi
      printf '%s\n' "$*" >>"$log"
      printf 'built-uki' >"$1/var/lib/omarchy-iso/prebuilt-uki.efi"
      echo generic >>"$calls"
    }
    with_image_overlay() {
      case $1 in
        build_generic_uki_in) echo generic ;;
        *) echo "$1" ;;
      esac >>"$calls"
    }
    build_qualcomm_prebuilt_uki() {
      printf 'built-qualcomm-uki' >"$root/var/lib/omarchy-iso/prebuilt-uki-qualcomm.efi"
      echo qualcomm >>"$calls"
    }
    build_n1x_prebuilt_uki() { echo n1x >>"$calls"; }
    umask 002
    eval "$splash_gate"
    if [[ $name == splash-existing ]]; then
      [[ $(<"$target") == $'format=1\nplatform=aarch64-n1x' ]] || fail "builder replaced the existing image target"
    else
      [[ ! -e $target ]] || fail "builder left an image target behind"
    fi
    eval "$uki_launches"
    eval "$uki_branch"
    wait
  ) >/dev/null
}

# expect_builds <name> <the builders it starts, sorted>
expect_builds() {
  local builds
  builds=$(sort "$work/calls-$1" | paste -sd ' ')
  [[ $builds == "$2" ]] || fail "$1 started ${builds:-no builder}, not ${2:-none}"
}

for parallel in 0 1; do
  run_uki_build "snapdragon-$parallel" "" 1 "$parallel"
  expect_builds "snapdragon-$parallel" qualcomm
  run_uki_build "ordinary-$parallel" "" "" "$parallel"
  expect_builds "ordinary-$parallel" "generic n1x"
done
[[ ! -e $work/chroot-snapdragon-0.log ]] || fail "Snapdragon build must not invoke arch-chroot/mkinitcpio for generic UKI: $(cat "$work/chroot-snapdragon-0.log")"
[[ ! -e $work/root-snapdragon-0/var/lib/omarchy-iso/prebuilt-uki.efi ]] || fail "Snapdragon build must remove stale prebuilt-uki.efi"
[[ $(cat "$work/root-snapdragon-0/var/lib/omarchy-iso/prebuilt-uki-qualcomm.efi") == "built-qualcomm-uki" ]] ||
  fail "Snapdragon aarch64 build did not invoke build_qualcomm_prebuilt_uki"
[[ -f $work/chroot-ordinary-0.log ]] || fail "ordinary build must invoke arch-chroot/mkinitcpio"
grep -Fq "mkinitcpio" "$work/chroot-ordinary-0.log" || fail "ordinary build did not invoke mkinitcpio: $(cat "$work/chroot-ordinary-0.log")"
grep -Fq -- "-U /var/lib/omarchy-iso/prebuilt-uki.efi" "$work/chroot-ordinary-0.log" ||
  fail "ordinary build did not target prebuilt-uki.efi: $(cat "$work/chroot-ordinary-0.log")"
[[ $(cat "$work/root-ordinary-0/var/lib/omarchy-iso/prebuilt-uki.efi") == "built-uki" ]] ||
  fail "ordinary build did not write prebuilt-uki.efi"
echo "ok - Snapdragon builds remove stale generic UKI without calling mkinitcpio, ordinary builds still build it"

run_uki_build splash-existing 1 "" 0
expect_builds splash-existing "generic n1x"

for parallel in 0 1; do
  run_uki_build "splash-snapdragon-$parallel" 1 1 "$parallel"
  expect_builds "splash-snapdragon-$parallel" qualcomm
  [[ -f "$work/root-splash-snapdragon-$parallel/var/lib/omarchy-iso/prebuilt-uki.splash" ]] ||
    fail "splash Snapdragon build did not record prebuilt-uki.splash"
  run_uki_build "splash-ordinary-$parallel" 1 "" "$parallel"
  expect_builds "splash-ordinary-$parallel" "generic n1x"
  [[ -f "$work/root-splash-ordinary-$parallel/var/lib/omarchy-iso/prebuilt-uki.splash" ]] ||
    fail "splash ordinary build did not record prebuilt-uki.splash"
  run_uki_build "splash-cix-$parallel" 1 "" "$parallel" 1
  expect_builds "splash-cix-$parallel" generic
  [[ -f "$work/root-splash-cix-$parallel/var/lib/omarchy-iso/prebuilt-uki.splash" ]] ||
    fail "splash CIX build did not record prebuilt-uki.splash"
done
grep -Fq "OMARCHY_SPLASH_NO_KMS=1" "$work/chroot-splash-ordinary-0.log" ||
  fail "splash generic UKI must pass OMARCHY_SPLASH_NO_KMS=1"
grep -Fq "LOCALE=en_US.UTF-8" "$work/chroot-splash-ordinary-0.log" ||
  fail "splash generic UKI must pass LOCALE=en_US.UTF-8"
run_uki_build "splash-missing-layouts" "missing-layouts" "" 0
expect_builds "splash-missing-layouts" n1x
[[ ! -e "$work/root-splash-missing-layouts/var/lib/omarchy-iso/prebuilt-uki.splash" ]] ||
  fail "missing layouts must fail closed without prebuilt-uki.splash"
[[ ! -e "$work/root-splash-missing-layouts/var/lib/omarchy-iso/prebuilt-uki.efi" ]] ||
  fail "serial prebuilt_ukis=0 must remove stale prebuilt-uki.efi"

# Verify derive_splash_uki_config sources all mkinitcpio.conf.d/*.conf in
# LC_ALL=C order (tolerating drop-ins ending with a false conditional), emits
# MODULES/BINARIES/FILES/HOOKS without autodetect/kms, requires both
# omarchy-splash and encrypt, and fails when any hook is missing.
run_derive_in_fixture() {
  local fixture=$1 kver=${2:-}
  (
    image_kver=$kver
    # shellcheck disable=SC2329 # invoked indirectly by derive_splash_uki_config
    arch-chroot() {
      local r=$1 script kver_env=""
      shift
      while [[ $# -gt 0 && $1 != "-c" ]]; do
        [[ $1 == KERNELVERSION=* ]] && kver_env=${1#KERNELVERSION=}
        shift
      done
      script=${2//\/etc\//$r/etc/}
      script=${script//\/usr\//$r/usr/}
      # Provide a stub modinfo inside the fixture shell when testing module filtering.
      if [[ -n $kver_env ]]; then
        script="modinfo() { case \$5 in thunderbolt) echo /usr/lib/modules/k/thunderbolt.ko.zst ;; ext4) echo '(builtin)' ;; i2c_hid_of) echo /usr/lib/modules/k/i2c_hid_of.ko.zst ;; *) return 1 ;; esac; }; $script"
      fi
      LC_ALL=C KERNELVERSION="$kver_env" bash -eo pipefail -c "$script"
    }
    derive_splash_uki_config "$fixture"
  )
}
hooks_root="$work/hooks-root"
mkdir -p "$hooks_root/etc/mkinitcpio.conf.d" "$hooks_root/etc/initcpio/install" "$hooks_root/usr/lib/initcpio/install"
cat >"$hooks_root/etc/mkinitcpio.conf" <<'MCONF'
FILES=(/etc/base.conf)
MCONF
cat >"$hooks_root/etc/mkinitcpio.conf.d/00-omarchy-hooks.conf" <<'HCONF'
HOOKS=(base udev omarchy-splash autodetect kms encrypt omarchy-snapshot-overlay omarchy-restore)
HCONF
cat >"$hooks_root/etc/mkinitcpio.conf.d/50-extra.conf" <<'HCONF'
echo "Selecting hooks (default)"
MODULES+=(thunderbolt ext4 i2c_hid_of? missing_mod)
BINARIES+=(/usr/bin/true)
FILES+=(/etc/extra.conf)
HOOKS+=(resume)
[[ -f /nonexistent ]] && FILES+=(/never)
HCONF
for h in base udev resume encrypt; do touch "$hooks_root/usr/lib/initcpio/install/$h"; done
for h in omarchy-splash omarchy-snapshot-overlay omarchy-restore; do touch "$hooks_root/etc/initcpio/install/$h"; done
derived=$(run_derive_in_fixture "$hooks_root" "7.3.6-omarchy" 2>/dev/null)
bash -n <<<"$derived" || fail "derive_splash_uki_config emitted invalid bash: $derived"
grep -Fqx "MODULES=(thunderbolt ext4 i2c_hid_of\?)" <<<"$derived" || fail "derive_splash_uki_config module filter unexpected: $derived"
grep -Fqx "BINARIES=(/usr/bin/true)" <<<"$derived" || fail "derive_splash_uki_config dropped BINARIES: $derived"
grep -Fqx "FILES=(/etc/base.conf /etc/extra.conf)" <<<"$derived" || fail "derive_splash_uki_config dropped base or extra FILES: $derived"
grep -Fqx "HOOKS=(base udev omarchy-splash encrypt omarchy-snapshot-overlay omarchy-restore resume)" <<<"$derived" ||
  fail "derive_splash_uki_config returned unexpected HOOKS: $derived"
rm -f "$hooks_root/etc/initcpio/install/omarchy-restore"
if run_derive_in_fixture "$hooks_root" >/dev/null 2>&1; then
  fail "derive_splash_uki_config must fail when a hook is missing from the image"
fi
touch "$hooks_root/etc/initcpio/install/omarchy-restore"
cat >"$hooks_root/etc/mkinitcpio.conf.d/00-omarchy-hooks.conf" <<'HCONF'
HOOKS=(base udev omarchy-splash autodetect kms omarchy-snapshot-overlay omarchy-restore)
HCONF
if run_derive_in_fixture "$hooks_root" >/dev/null 2>&1; then
  fail "derive_splash_uki_config must fail when encrypt is missing"
fi
cat >"$hooks_root/etc/mkinitcpio.conf.d/00-omarchy-hooks.conf" <<'HCONF'
HOOKS=(base udev omarchy-splash autodetect kms encrypt omarchy-snapshot-overlay omarchy-restore)
HCONF
cat >"$hooks_root/etc/mkinitcpio.conf.d/60-broken.conf" <<'HCONF'
FILES+=(/etc/extra)
HOOKS+=(
HCONF
if run_derive_in_fixture "$hooks_root" >/dev/null 2>&1; then
  fail "derive_splash_uki_config must fail closed on syntax error in a drop-in"
fi
rm -f "$hooks_root/etc/mkinitcpio.conf.d/60-broken.conf"
# Verify with_image_overlay runs in private mount/PID namespaces (never calling
# umount in the shared namespace), passes arrays through _write_overlay_env, and
# preserves exit status 2 (fatal size gate).
overlay_rc=0
: >"$work/unshare.log"
(
  root="$work/overlay-root"
  # shellcheck disable=SC2034 # serialized by _write_overlay_env
  qcom_modules=(alpha beta)
  mkdir -p "$root"
  # shellcheck disable=SC2329 # stubs for with_image_overlay
  unshare() {
    printf '%s\n' "$*" >>"$work/unshare.log"
    while [[ $# -gt 0 && $1 == -* ]]; do
      [[ $1 == --propagation ]] && shift
      shift
    done
    "$@"
  }
  # shellcheck disable=SC2329
  mount() { return 0; }
  # shellcheck disable=SC2329
  umount() { echo "unexpected umount" >&2; return 99; }
  # shellcheck disable=SC2329
  check_env() { [[ ${qcom_modules[1]} == beta ]] || return 1; return 2; }
  with_image_overlay check_env
) >/dev/null 2>&1 || overlay_rc=$?
(( overlay_rc == 2 )) || fail "with_image_overlay lost fatal exit status 2 or array env (got $overlay_rc)"
grep -Fq -- "--mount --propagation private --fork --pid --mount-proc --kill-child" "$work/unshare.log" ||
  fail "with_image_overlay did not isolate mounts/PIDs via unshare: $(cat "$work/unshare.log")"
# Verify RTX Spark and Qualcomm splash builds actually invoke mkinitcpio with
# LOCALE=en_US.UTF-8, and verify Qualcomm quiet-efivars insertion with base
# first, later, and absent.
eval "$(sed -n '/^record_modprobe_blocks() {$/,/^}$/p' "$builder")"
eval "$(awk '/^build_n1x_uki_stage\(\) \{$/,/^# Set up RTX Spark/ { if (/^# Set up RTX Spark/) exit; print }' "$builder")"
eval "$(awk '/^build_qualcomm_uki_in\(\) \{$/,/^build_qualcomm_prebuilt_uki\(\) \{$/ { if (/^build_qualcomm_prebuilt_uki/) exit; print }' "$builder")"
n1x_merged="$work/n1x-merged"
n1x_out="$work/n1x-out"
mkdir -p "$n1x_merged/etc/modprobe.d" "$n1x_merged/usr/lib/modprobe.d" "$n1x_merged/var/lib/omarchy-iso" "$n1x_out"
printf 'blacklist  nouveau\noptions nvidia_drm modeset=1\n' >"$n1x_merged/usr/lib/modprobe.d/nvidia-utils.conf"
cat >"$n1x_merged/etc/mkinitcpio-prebuilt-uki.conf" <<'CONF'
MODULES=(thunderbolt)
HOOKS=(base udev omarchy-splash encrypt)
CONF
: >"$work/n1x-chroot.log"
# shellcheck disable=SC2034 # read by eval-loaded build_n1x_uki_stage
(
  root="$n1x_merged"
  uki_tmp=""
  splash_uki=1
  image_kver="7.3.6-omarchy"
  n1x_lines=("MODULES+=(nvidia)")
  : >"$root/var/lib/omarchy-iso/prebuilt-uki.modules"
  # shellcheck disable=SC2329
  uname() { echo aarch64; }
  # shellcheck disable=SC2329
  arch-chroot() {
    printf '%s\n' "$*" >>"$work/n1x-chroot.log"
    if [[ ${2:-} == "lsinitcpio" ]]; then
      printf 'usr/lib/modules/7.3.6-omarchy/kernel/drivers/video/nvidia-drm.ko.zst\n'
      return 0
    fi
    printf 'uki' >"$1/var/lib/omarchy-iso/prebuilt-uki-n1x.efi"
  }
  build_n1x_uki_stage "$n1x_merged" "$n1x_out"
) >/dev/null
grep -Fq "LOCALE=en_US.UTF-8 mkinitcpio" "$work/n1x-chroot.log" ||
  fail "build_n1x_uki_stage did not invoke mkinitcpio with LOCALE=en_US.UTF-8: $(cat "$work/n1x-chroot.log")"
grep -Fq "MODULES+=(nvidia)" "$n1x_merged/etc/mkinitcpio-prebuilt-uki-n1x.conf" ||
  fail "build_n1x_uki_stage did not append RTX Spark modules"
[[ $(cat "$n1x_out/prebuilt-uki-n1x.modprobe") == "blacklist nouveau" ]] ||
  fail "build_n1x_uki_stage did not record RTX Spark modprobe blacklists"
[[ $(cat "$n1x_out/prebuilt-uki-n1x.initrd-mods") == "nvidia_drm" ]] ||
  fail "build_n1x_uki_stage did not record RTX Spark initrd modules"

run_qcom_in_fixture() {
  local name=$1 hooks_line=$2
  local qm="$work/qcom-$name-m" qo="$work/qcom-$name-o"
  mkdir -p "$qm/etc/mkinitcpio.conf.d" "$qm/boot/dtbs/linux-omarchy/qcom" \
    "$qm/usr/lib/systemd-stub-omarchy" "$qm/usr/lib/systemd/boot/hwids/aa64" "$qm/var/lib/omarchy-iso" "$qo"
  : >"$qm/usr/lib/systemd-stub-omarchy/linuxaa64.efi.stub"
  : >"$qm/boot/dtbs/linux-omarchy/qcom/x1e-test.dtb"
  cat >"$qm/etc/mkinitcpio-prebuilt-uki.conf" <<CONF
MODULES=(early_derived)
$hooks_line
CONF
  : >"$work/qcom-$name-chroot.log"
  # shellcheck disable=SC2034 # read by eval-loaded build_qualcomm_uki_in
  (
    root="$qm"
    uki_tmp=""
    splash_uki=1
    image_kver="7.3.6-omarchy"
    image_kernel="linux-omarchy"
    qcom_modules=(qcom_mod)
    QUALCOMM_ADRENO_FIRMWARE=()
    # shellcheck disable=SC2329
    uname() { echo aarch64; }
    # shellcheck disable=SC2329
    qualcomm_dtb_compatibles() { echo "test,board"; }
    # shellcheck disable=SC2329
    qualcomm_initramfs_inputs() { echo "inputs"; }
    # shellcheck disable=SC2329
    arch-chroot() {
      printf '%s\n' "$*" >>"$work/qcom-$name-chroot.log"
      case "$*" in
        *"modinfo -k"*) printf 'qcom_mod\t/m/qcom.ko\nearly_derived\t/m/early.ko\n' ;;
        *"ukify inspect"*) printf '.hwids:\n.dtbauto:\n' ;;
        *"mkinitcpio"*) printf 'uki' >"$1/var/lib/omarchy-iso/prebuilt-uki-qualcomm.efi" ;;
        *"lsinitcpio"*) printf 'usr/lib/modules/7.3.6-omarchy/kernel/drivers/bcma/bcma.ko.zst\n' ;;
      esac
    }
    BUILDER_DIR="$(dirname -- "$builder")"
    build_qualcomm_uki_in "$qm" "$qm" "$qo"
  ) >/dev/null 2>&1
}
run_qcom_in_fixture "base-first" "HOOKS=(base udev omarchy-splash encrypt)" ||
  fail "build_qualcomm_uki_in failed when base is first"
grep -Fq "HOOKS=(base omarchy-quiet-efivars udev omarchy-splash encrypt)" "$work/qcom-base-first-m/etc/mkinitcpio-prebuilt-uki-qualcomm.conf" ||
  fail "Qualcomm quiet-efivars missing when base is first"
grep -Fq "LOCALE=en_US.UTF-8 mkinitcpio" "$work/qcom-base-first-chroot.log" ||
  fail "build_qualcomm_uki_in did not invoke mkinitcpio with LOCALE=en_US.UTF-8"
grep -Fq "early_derived" "$work/qcom-base-first-o/prebuilt-uki-qualcomm.modules" ||
  fail "build_qualcomm_uki_in dropped derived splash module"
[[ -f "$work/qcom-base-first-o/prebuilt-uki-qualcomm.modprobe" ]] ||
  fail "build_qualcomm_uki_in did not record prebuilt-uki-qualcomm.modprobe"
[[ $(cat "$work/qcom-base-first-o/prebuilt-uki-qualcomm.initrd-mods") == "bcma" ]] ||
  fail "build_qualcomm_uki_in did not record prebuilt-uki-qualcomm.initrd-mods"
run_qcom_in_fixture "base-later" "HOOKS=(early base udev omarchy-splash encrypt)" ||
  fail "build_qualcomm_uki_in failed when base is not first"
grep -Fq "HOOKS=(early base omarchy-quiet-efivars udev omarchy-splash encrypt)" "$work/qcom-base-later-m/etc/mkinitcpio-prebuilt-uki-qualcomm.conf" ||
  fail "Qualcomm quiet-efivars missing when base is not first"
if run_qcom_in_fixture "base-absent" "HOOKS=(udev omarchy-splash encrypt)"; then
  fail "build_qualcomm_uki_in must fail closed when base hook is absent"
fi
grep -Fq 'prebuilt-uki.kver' "$builder" || fail "build-root-image.sh does not record prebuilt-uki.kver"
echo "ok - an image with the boot splash derives MODULES/BINARIES/FILES/HOOKS, preserves fatal size exit 2, passes UTF-8 LOCALE, and records prebuilt-uki.splash"

# The builder invokes mkinitcpio -c/-U directly and never through a preset.
# Leaving an orphaned mkinitcpio preset pointing at prebuilt-uki.efi caused
# unmasked 90-mkinitcpio-install.hook runs inside build-try-layer.sh to build
# ~239 MiB kms UKIs into both omarchy-try.sfs and omarchy-try-nvidia-open.sfs.
if grep -Fq 'default_uki="/var/lib/omarchy-iso/prebuilt-uki.efi"' "$builder"; then
  fail "build-root-image.sh still writes an orphaned mkinitcpio preset for prebuilt-uki.efi"
fi
grep -Fq 'bash /builder/build-try-layer.sh "$root" "$OMARCHY_TRY_LAYER" "${OMARCHY_TRY_CHANNEL:-stable}" "$effective_pacman_conf"' "$builder" ||
  fail "build-root-image.sh must pass effective_pacman_conf (with boot hooks masked) to build-try-layer.sh"
echo "ok - build-root-image.sh writes no orphaned UKI preset and masks boot hooks for build-try-layer.sh"

# Every Omarchy boot-image rebuild pacman hook must be masked in build-root-image.sh's
# deferred_boot_hooks so pacstrap never tries to rebuild UKIs or Limine entries
# inside the ESP-less root-image chroot.
deferred_block=$(sed -n '/^deferred_boot_hooks=(/,/^)/p' "$builder")
for hook in 90-omarchy-boot-splash.hook 91-omarchy-initcpio-rebuild.hook; do
  grep -Eq "^[[:space:]]+${hook//./\.}([[:space:]]|$)" <<<"$deferred_block" ||
    fail "build-root-image.sh deferred_boot_hooks must mask $hook"
done
echo "ok - build-root-image.sh masks Omarchy boot-image rebuild pacman hooks"


# record_uki_initrd_mods normalizes .ko* module names from lsinitcpio and fails
# if lsinitcpio fails or returns no loadable modules.
(
  # shellcheck disable=SC2329 # stub for record_uki_initrd_mods
  arch-chroot() {
    case "${TEST_CASE:-ok}" in
      ok)
        printf '%s\n' \
          "usr/lib/modules/7.3.6-omarchy/modules.dep" \
          "usr/lib/modules/7.3.6-omarchy/kernel/arch/x86/crypto/aesni-intel.ko.zst" \
          "usr/lib/modules/7.3.6-omarchy/kernel/drivers/bcma/bcma.ko.xz" \
          "usr/lib/modules/7.3.6-omarchy/kernel/drivers/ssb/ssb.ko" \
          "usr/lib/modules/7.3.6-omarchy/kernel/drivers/bcma/bcma.ko.zst" \
          "etc/vconsole.conf"
        ;;
      empty)
        printf 'etc/vconsole.conf\nusr/bin/busybox\n'
        ;;
      fail)
        return 1
        ;;
    esac
  }
  record_uki_initrd_mods /fake /var/lib/omarchy-iso/prebuilt-uki.efi "$work/mods.out" ||
    fail "record_uki_initrd_mods failed on valid lsinitcpio output"
  [[ $(cat "$work/mods.out") == $'aesni_intel\nbcma\nssb' ]] ||
    fail "record_uki_initrd_mods output mismatch: $(cat "$work/mods.out")"
  if TEST_CASE=empty record_uki_initrd_mods /fake /var/lib/omarchy-iso/prebuilt-uki.efi "$work/mods-empty.out"; then
    fail "record_uki_initrd_mods accepted an initrd listing with zero .ko modules"
  fi
  [[ ! -e "$work/mods-empty.out" ]] || fail "record_uki_initrd_mods left an empty output file"
  if TEST_CASE=fail record_uki_initrd_mods /fake /var/lib/omarchy-iso/prebuilt-uki.efi "$work/mods-fail.out"; then
    fail "record_uki_initrd_mods ignored lsinitcpio failure"
  fi
)
echo "ok - record_uki_initrd_mods normalizes .ko* basenames and refuses empty or failed listings"
