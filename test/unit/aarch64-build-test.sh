#!/bin/bash
#
# Static checks for the aarch64 / RTX Spark build overlay. These run without Docker
# and guard the pieces that a wrong edit would silently break: the entrypoint's
# argument contract, the GRUB templating markers, the arm64 archiso patch
# still applying to the pinned submodule, and the manifest filter.

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
fixture=$(mktemp -d)
trap 'rm -rf "$fixture" /tmp/omarchy-aarch64-base.packages' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# The arm64 archiso patches are checked against the pinned submodule. A
# checkout without it skips those checks; CI fetches it, so there a missing
# submodule fails rather than passing checks that never ran.
have_archiso() {
  [[ -f "$ROOT/archiso/archiso/mkarchiso" ]] && return 0
  [[ -n ${CI:-} || -n ${GITHUB_ACTIONS:-} ]] && fail "the archiso submodule is not checked out, so the arm64 patches go unchecked"
  echo "skip: the archiso submodule is not checked out, so the arm64 patches go unchecked" >&2
  return 1
}

# --- entrypoint argument contract -------------------------------------------
bash -n "$ROOT/bin/omarchy-iso-make" "$ROOT/builder/build-iso.sh" \
  "$ROOT/builder/aarch64-package-filter.sh" "$ROOT/builder/qcom-oem-firmware.sh" "$ROOT/builder/grub-platform.sh" \
  "$ROOT/builder/archiso-aarch64-mkinitcpio.sh" "$ROOT/builder/archiso-aarch64-grub-modules.sh" \
  "$ROOT/builder/node-release.sh" "$ROOT/builder/arm64-kernel-image.sh" \
  "$ROOT/builder/radxa/live-display-install" \
  "$ROOT/builder/n1x-dev-ssh/omarchy-n1x-dev-ssh" "$ROOT/configs/airootfs/root/.automated_script.sh" \
  "$ROOT/builder/thor/omarchy-hw-platform" "$ROOT/builder/thor/fix-initcpio-l4t-modules.sh"

grep -Eq '^ *CONTAINER_IMAGE=ghcr\.io/menci/archlinuxarm@sha256:[0-9a-f]{64}$' "$ROOT/bin/omarchy-iso-make" || fail "aarch64 container is not pinned by digest on ghcr.io"
grep -Eq 'requires? (--package-dir DIR|the package bundle)' "$ROOT/bin/omarchy-iso-make" "$ROOT/builder/build-iso.sh" \
  && fail "an aarch64 build still requires a package bundle, though edge publishes linux-omarchy"
grep -Fq 'ships no $required' "$ROOT/builder/build-iso.sh" || fail "a runtime without the platform support is not refused"
required_lines=$(sed -n '/^  required_platform_files=(/,/^  for required in /p' "$ROOT/builder/build-iso.sh")
for required in bin/omarchy-hw-platform install/omarchy-aarch64-n1x.packages install/omarchy-aarch64-gb10.packages; do
  grep -Fq -- "$required" <<<"${required_lines%%if *}" || fail "a runtime without $required is not refused"
done
# The Snapdragon setup is required only of the runtime a Snapdragon image installs.
for required in install/hardware/qualcomm/dtb-uki.sh install/omarchy-aarch64-qualcomm.packages; do
  grep -Fq -- "$required" <<<"${required_lines%%if *}" && fail "the plain aarch64 image requires the Snapdragon setup $required"
  grep -Fq -- "$required" <<<"$required_lines" || fail "a Snapdragon image takes a runtime without $required"
done
# The Radxa Orion setup is required only of the runtime a --cix image installs.
for required in install/hardware/radxa/orion.sh install/omarchy-other-aarch64.packages; do
  grep -Fq -- "$required" <<<"${required_lines%%if *}" && fail "the plain aarch64 image requires the CIX setup $required"
  grep -Fq -- "$required" <<<"$required_lines" || fail "a --cix image takes a runtime without $required"
done
grep -Fq 'sha256sum --check --strict --quiet SHA256SUMS' "$ROOT/bin/omarchy-iso-make" || fail "bundle checksums are not verified on the host"
grep -Fq -- '-v "$PACKAGE_DIR:/packages:ro"' "$ROOT/bin/omarchy-iso-make" || fail "bundle is not mounted read-only at /packages"
grep -Fq '/var/cache/pacman/pkg:/var/cache/pacman/pkg' "$ROOT/bin/omarchy-iso-make" && fail "host pacman cache would leak into builds"
grep -Fq 'builder_pkg_${OMARCHY_MIRROR}_${OMARCHY_ARCH}' "$ROOT/bin/omarchy-iso-make" || fail "builder package cache is not isolated by channel and arch"
grep -Fq 'OFFLINE_REPO_BUILD_CACHE_DIR="$HOME/.cache/omarchy/iso_${OMARCHY_MIRROR}_${OMARCHY_ARCH}${SNAPDRAGON:+_snapdragon}${CIX:+_cix}${THOR:+_thor}/airootfs/var/cache/omarchy"' "$ROOT/bin/omarchy-iso-make" || fail "the Thor build shares its offline cache with the other aarch64 builds"
grep -Fq 'aarch64 builds use the stable, rc or edge channel' "$ROOT/builder/build-iso.sh" || fail "an aarch64 build accepts a channel it has no config for"
grep -Fq 'OMARCHY_KERNEL=linux-omarchy' "$ROOT/bin/omarchy-iso-make" || fail "an aarch64 image does not boot linux-omarchy"
grep -Fq -- '--kernel' "$ROOT/bin/omarchy-iso-make" && fail "an aarch64 build still offers a choice of kernel"
grep -Fq 'OMARCHY_ARM_PLATFORM' "$ROOT/bin/omarchy-iso-make" "$ROOT/builder/build-iso.sh" && fail "an aarch64 build still asks which board it is for"
grep -Fq "ALL_kver='/boot/vmlinuz-linux-omarchy'" "$ROOT/builder/linux-omarchy.preset" || fail "the live preset does not boot linux-omarchy"
grep -Fq "ALL_kver='/boot/vmlinuz-linux-omarchy-cix'" "$ROOT/builder/linux-omarchy-cix.preset" || fail "the CIX live preset does not boot linux-omarchy-cix"
grep -Fq "archiso_image='/boot/initramfs-linux-omarchy-cix.img'" "$ROOT/builder/linux-omarchy-cix.preset" || fail "the CIX live preset writes the wrong initramfs path"
grep -Fq 'echo "$OMARCHY_KERNEL" > "$build_cache_dir/airootfs/root/omarchy_kernel"' "$ROOT/builder/build-iso.sh" || fail "the installer is not told which kernel to install"

# --- builder wiring -----------------------------------------------------------
grep -Fq 'online_pacman_conf="/configs/pacman-online-aarch64-${OMARCHY_MIRROR}.conf"' "$ROOT/builder/build-iso.sh" || fail "aarch64 does not use its own online pacman config for the channel"
if grep -Fq -- '--config "/configs/pacman-online-' "$ROOT/builder/build-iso.sh"; then
  fail "a pacman call still hardcodes the x86 mirror config"
fi
grep -Fq 'configure_archiso_aarch64_mkinitcpio' "$ROOT/builder/build-iso.sh" || fail "live initramfs is not adapted for aarch64"
grep -Fq 'kernel_options="console=tty0 acpi=nospcr initramfs_async=0"' "$ROOT/builder/build-iso.sh" || fail "aarch64 live boot does not pin the panel console"
grep -Fq 'boot_splash_kernel_options="quiet loglevel=3 ' "$ROOT/builder/build-iso.sh" || fail "aarch64 live boot is not quiet"
grep -Fq 'plymouth.enable=0 console=tty0' "$ROOT/builder/build-iso.sh" && fail "aarch64 live boot still turns Plymouth off"
grep -Fq '"$mkarchiso_command" -v -w' "$ROOT/builder/build-iso.sh" || fail "builder does not use the patched mkarchiso on aarch64"
# pacman takes the first repository carrying a name: the platform bundle, then
# Omarchy's aarch64 repo, then Arch Linux ARM. Each channel's config is edge's
# with that channel's [omarchy] repo and Arch Linux ARM mirror, as x86_64's
# pacman-online-<channel>.conf are.
for channel in stable rc edge; do
  conf=$ROOT/configs/pacman-online-aarch64-$channel.conf
  [[ -f $conf ]] || fail "no aarch64 online pacman config for $channel"
  host=arm-mirror.omarchy.org
  [[ $channel == edge ]] || host=arm-$channel-mirror.omarchy.org
  repos=$(grep -E '^\[|^Server' "$conf" | grep -v '^\[options\]' | paste -sd' ')
  [[ $repos == "[platform] Server = file:///packages [omarchy] Server = https://pkgs.omarchy.org/$channel/\$arch [core] Server = https://$host/\$arch/\$repo [extra] Server = https://$host/\$arch/\$repo [alarm] Server = https://$host/\$arch/\$repo [aur] Server = https://$host/\$arch/\$repo" ]] \
    || fail "aarch64 $channel repositories are wrong: $repos"
  diff <(grep -Ev '^Server|^#' "$ROOT/configs/pacman-online-aarch64-edge.conf") <(grep -Ev '^Server|^#' "$conf") >/dev/null \
    || fail "aarch64 $channel config differs from edge's in more than its servers"
done
grep -Fq 'sed -i "s|^Server = https://pkgs' "$ROOT/builder/build-iso.sh" && fail "an aarch64 build still rewrites its [omarchy] server"
# --- build container: Landlock detection and curl downloads -------------------
# A container leaves securityfs unmounted, so /sys/kernel/security/lsm reads as
# absent although the kernel has Landlock; the builder mounts securityfs before
# deciding whether pacman needs --disable-sandbox, and only with the sandbox
# configures the curl XferCommand (without it pacman runs XferCommand
# unprivileged, which cannot write the download).
landlock_fn=$(sed -n '/^pacman_landlock() {$/,/^}$/p' "$ROOT/builder/build-iso.sh")
[[ -n $landlock_fn ]] || fail "the builder has no pacman_landlock function"
xfer_fn=$(sed -n '/^add_curl_xfer_command() {$/,/^}$/p' "$ROOT/builder/build-iso.sh")
[[ -n $xfer_fn ]] || fail "the builder has no add_curl_xfer_command function"
sysroot=$fixture/sys/kernel/security
mkdir -p "$sysroot"
mount_log=$fixture/mount.log
landlock_rc() {      # pacman_landlock against the fixture's LSM list
  (
    eval "${landlock_fn//\/sys\/kernel\/security/$sysroot}"
    pacman_landlock
  ) >/dev/null 2>&1
}

# the kernel lists Landlock: usable, and securityfs is not touched
printf 'lockdown,capability,landlock,yama\n' >"$sysroot/lsm"
mount() { echo mount >>"$mount_log"; return 1; }
: >"$mount_log"
landlock_rc || fail "Landlock in the kernel's LSM list is not detected"
[[ ! -s $mount_log ]] || fail "securityfs is mounted although the LSM list is readable"

# the list is unreadable and mounting securityfs reveals Landlock (the
# privileged build container): usable
rm -f "$sysroot/lsm"
mount() { echo mount >>"$mount_log"; printf 'capability,landlock\n' >"$sysroot/lsm"; }
: >"$mount_log"
landlock_rc || fail "Landlock is not detected after mounting securityfs"
[[ $(grep -c . "$mount_log") == 1 ]] || fail "securityfs was not mounted once: $(cat "$mount_log")"

# the list is unreadable and mounting securityfs fails: not usable, so the
# --disable-sandbox wrapper (and no curl XferCommand) applies
rm -f "$sysroot/lsm"
mount() { echo mount >>"$mount_log"; return 1; }
: >"$mount_log"
if landlock_rc; then fail "Landlock is assumed although neither the list nor securityfs is readable"; fi
[[ $(grep -c . "$mount_log") == 1 ]] || fail "securityfs was not tried once: $(cat "$mount_log")"

# a kernel without Landlock: not usable, and the readable list is not mounted over
printf 'lockdown,capability,yama\n' >"$sysroot/lsm"
: >"$mount_log"
if landlock_rc; then fail "a kernel without Landlock is taken for one with it"; fi
[[ ! -s $mount_log ]] || fail "securityfs is mounted although the LSM list is readable"
unset -f mount

# The wrapper and the XferCommand are wired to that decision: the wrapper to
# the negative branch, the curl command only while pacman_sandbox is set.
grep -Fq 'if ! pacman_landlock; then' "$ROOT/builder/build-iso.sh" || fail "the --disable-sandbox wrapper is not decided by pacman_landlock"
grep -Fq 'if [[ -n $pacman_sandbox ]]; then' "$ROOT/builder/build-iso.sh" || fail "the curl XferCommand is not decided by pacman_sandbox"
grep -Fq 'add_curl_xfer_command /etc/pacman.conf' "$ROOT/builder/build-iso.sh" || fail "the build container's pacman.conf gets no curl XferCommand"
grep -Fq 'add_curl_xfer_command "$online_pacman_conf"' "$ROOT/builder/build-iso.sh" || fail "the aarch64 online configuration gets no curl XferCommand"

# add_curl_xfer_command inserts the command into the [options] section
eval "$xfer_fn"
conf=$fixture/pacman.conf
printf '[options]\nHoldPkg = pacman glibc\n\n[core]\nServer = https://example.invalid/\n' >"$conf"
add_curl_xfer_command "$conf"
[[ $(sed -n 2p "$conf") == 'XferCommand = /usr/bin/curl --connect-timeout 30 --speed-limit 1000 --speed-time 120 --retry 8 --retry-delay 2 --retry-all-errors -L -C - -f -o %o %u' ]] \
  || fail "add_curl_xfer_command did not put the XferCommand under [options]: $(head -3 "$conf")"
[[ $(grep -c '^XferCommand' "$conf") == 1 ]] || fail "add_curl_xfer_command added the XferCommand more than once"

# The sandbox decision and the injection are exercised together against fixture
# paths: with Landlock pacman_sandbox stays set and both pacman configurations
# get the curl XferCommand; without it (or when securityfs cannot be mounted)
# the --disable-sandbox wrapper is installed and neither configuration changes.
sandbox_block=$(sed -n '/^pacman_sandbox=1$/,/^fi$/p' "$ROOT/builder/build-iso.sh")
[[ -n $sandbox_block ]] || fail "the builder no longer derives pacman_sandbox from pacman_landlock"
inject_block=$(sed -n '/^  if \[\[ -n \$pacman_sandbox \]\]; then$/,/^  fi$/p' "$ROOT/builder/build-iso.sh")
[[ -n $inject_block ]] || fail "the builder no longer gates the curl XferCommand on pacman_sandbox"
wrapper=$fixture/usr/local/bin/pacman
mkdir -p "$(dirname "$wrapper")"
builder_pacman_conf=$fixture/etc/pacman.conf
mkdir -p "$(dirname "$builder_pacman_conf")"
online_conf=$fixture/online-pacman.conf
reset_sandbox_fixture() {
  rm -f "$wrapper"
  printf '[options]\nHoldPkg = pacman glibc\n' >"$builder_pacman_conf"
  printf '[options]\nHoldPkg = pacman glibc\n' >"$online_conf"
}
sandbox_apply() {   # the builder's decision block + injection, on fixture paths
  # sandbox_apply runs in an `||` list, where errexit is off: a failing eval
  # must exit the subshell itself instead of being masked by the printf below.
  (
    eval "${landlock_fn//\/sys\/kernel\/security/$sysroot}" || exit 1
    eval "${sandbox_block//\/usr\/local\/bin\/pacman/$wrapper}" || exit 1
    online_pacman_conf=$online_conf
    eval "${inject_block//\/etc\/pacman.conf/$builder_pacman_conf}" || exit 1
    printf 'sandbox=[%s]\n' "${pacman_sandbox:-}"
  )
}

# Landlock available: no wrapper, and both configurations download through curl
reset_sandbox_fixture
printf 'capability,landlock\n' >"$sysroot/lsm"
out=$(sandbox_apply) || fail "the sandbox decision or the injection fails with Landlock: $out"
[[ $out == *'sandbox=[1]'* ]] || fail "pacman_sandbox is not set with Landlock: $out"
[[ ! -e $wrapper ]] || fail "a --disable-sandbox wrapper is installed although Landlock is available"
for conf in "$builder_pacman_conf" "$online_conf"; do
  [[ $(sed -n 2p "$conf") == 'XferCommand = /usr/bin/curl --connect-timeout 30 --speed-limit 1000 --speed-time 120 --retry 8 --retry-delay 2 --retry-all-errors -L -C - -f -o %o %u' ]] \
    || fail "no curl XferCommand under [options] in $conf: $(head -3 "$conf")"
  [[ $(grep -c '^XferCommand' "$conf") == 1 ]] || fail "$conf got the XferCommand more than once"
done

# no Landlock: wrapper installed, neither configuration gets the curl XferCommand
reset_sandbox_fixture
printf 'lockdown,capability,yama\n' >"$sysroot/lsm"
out=$(sandbox_apply) || fail "the sandbox decision fails without Landlock: $out"
[[ $out == *'sandbox=[]'* ]] || fail "pacman_sandbox stays set without Landlock: $out"
[[ -x $wrapper ]] || fail "no executable --disable-sandbox wrapper without Landlock"
[[ $(cat "$wrapper") == $'#!/bin/sh\nexec /usr/bin/pacman --disable-sandbox "$@"' ]] \
  || fail "the wrapper does not disable pacman's sandbox: $(cat "$wrapper")"
for conf in "$builder_pacman_conf" "$online_conf"; do
  [[ $(grep -c '^XferCommand' "$conf") == 0 ]] || fail "$conf gets a curl XferCommand without the sandbox"
done

# unreadable LSM list and a failed securityfs mount: the same fallback
reset_sandbox_fixture
rm -f "$sysroot/lsm"
mount() { echo mount >>"$mount_log"; return 1; }
: >"$mount_log"
out=$(sandbox_apply) || fail "the sandbox decision fails when securityfs cannot be mounted: $out"
unset -f mount
[[ $out == *'sandbox=[]'* ]] || fail "pacman_sandbox stays set when securityfs cannot be mounted: $out"
[[ -x $wrapper ]] || fail "no --disable-sandbox wrapper when securityfs cannot be mounted"
[[ $(grep -c '^XferCommand' "$builder_pacman_conf") == 0 && $(grep -c '^XferCommand' "$online_conf") == 0 ]] \
  || fail "a curl XferCommand is configured when securityfs cannot be mounted"
[[ $(grep -c . "$mount_log") == 1 ]] || fail "securityfs was not tried once when unreadable: $(cat "$mount_log")"
grep -Fq 'repo-add -q "$bundle_index/platform.db.tar.gz"' "$ROOT/builder/build-iso.sh" || fail "bundle is not indexed as the [platform] repo"
grep -Fq 'arch="${OMARCHY_ARCH:-x86_64}"' "$ROOT/configs/profiledef.sh" || fail "profiledef ignores OMARCHY_ARCH"
# The live initramfs size gate looks where mkarchiso puts it for the build's
# architecture: <install_dir>/boot/<arch>. The builder's own gate, run on a
# small and an oversized initramfs for each architecture.
initramfs_gate=$(sed -n '/^live_initramfs_limit=/,/^done$/p' "$ROOT/builder/build-iso.sh")
[[ -n $initramfs_gate ]] || fail "the builder no longer gates the live initramfs size"
for platform in x86_64 aarch64; do
  mkdir -p "$fixture/gate-$platform/work/iso/arch/boot/$platform"
  live_img="$fixture/gate-$platform/work/iso/arch/boot/$platform/initramfs-linux-omarchy.img"
  truncate -s 96M "$live_img"
  (build_cache_dir="$fixture/gate-$platform" iso_subdir=arch/$platform OMARCHY_ARCH=$platform; eval "$initramfs_gate") >/dev/null 2>&1 \
    || fail "the live initramfs size gate does not find the $platform initramfs"
  truncate -s 129M "$live_img"
  # shellcheck disable=SC2034 # read by the gate run through eval
  (build_cache_dir="$fixture/gate-$platform" iso_subdir=arch/$platform OMARCHY_ARCH=$platform; eval "$initramfs_gate") >/dev/null 2>&1 \
    && fail "a 129 MiB $platform live initramfs passes the 128 MiB gate"
done

# --- GRUB templating -----------------------------------------------------------
for cfg in grub.cfg loopback.cfg; do
  src="$ROOT/configs/grub/$cfg"
  grep -Fqx 'set live_kernel=%KERNEL%' "$src" || fail "$cfg does not template the kernel"
  grep -Fq 'vmlinuz-%LIVE_KERNEL%' "$src" || fail "$cfg entries do not boot the selected kernel"
  grep -Fq "if [ \"\${sys_vendor}\" == 'Apple Inc.' ]; then" "$src" || fail "$cfg boots linux-t2 on a machine Apple did not make"
  grep -Fq '%BOOT_SPLASH_KERNEL_OPTIONS%%KERNEL_OPTIONS%' "$src" || fail "$cfg does not template boot options"
  grep -Fq -- "--id 'n1x-recovery'" "$src" || fail "$cfg lacks the RTX Spark recovery entry"
  grep -Fq 'omarchy.n1x_recovery=1 acpi=nospcr' "$src" || fail "$cfg recovery entry lacks acpi=nospcr"
  source "$ROOT/builder/grub-platform.sh"
  for platform in x86_64 aarch64; do
    cp "$src" "$fixture/$platform-$cfg"
    configure_grub_platform "$fixture/$platform-$cfg" "$platform"
    # A placeholder nothing fills reaches the kernel's command line as
    # literal text. mkarchiso fills %INSTALL_DIR%, %ARCH% and %ARCHISO_UUID%;
    # build-iso.sh's sed fills the rest.
    for placeholder in $(LC_ALL=C grep -Eo '%[A-Z_]+%' "$fixture/$platform-$cfg" | sort -u); do
      case $placeholder in %INSTALL_DIR% | %ARCH% | %ARCHISO_UUID%) continue ;; esac
      grep -Fq -- "-e \"s|$placeholder|" "$ROOT/builder/build-iso.sh" ||
        fail "$cfg ($platform) has $placeholder, which build-iso.sh does not fill"
    done
    sed -i -e 's|%KERNEL%|linux-omarchy|g' -e 's|%BOOT_SPLASH_KERNEL_OPTIONS%|quiet |g' \
      -e 's|%KERNEL_OPTIONS%|console=tty0|g' \
      -e 's|%INSTALL_DIR%|arch|g' -e "s|%ARCH%|$platform|g" -e 's|%ARCHISO_UUID%|x|g' "$fixture/$platform-$cfg"
    LC_ALL=C grep -Eo '%[A-Z_]+%' "$fixture/$platform-$cfg" && fail "$cfg ($platform) keeps a placeholder the fixture does not fill"
    if command -v grub-script-check >/dev/null; then
      grub-script-check "$fixture/$platform-$cfg" || fail "$cfg ($platform) is not valid GRUB script"
    else
      echo "SKIP: $cfg ($platform) syntax check needs grub-script-check"
    fi
    if [[ $platform == aarch64 ]]; then
      grep -Fq 'n1x-recovery' "$fixture/$platform-$cfg" || fail "the aarch64 menu lost the RTX Spark recovery entry in $cfg"
      grep -Eq 'orion|clk_ignore_unused.*cma=|earlymodules=' "$fixture/$platform-$cfg" \
        && fail "CIX Orion boot options leaked into plain aarch64 $cfg"
      # No T2 Mac is arm64. Ventoy hooks the initramfs it finds by literal
      # path here; without the hook an arm64 boot from its stick can't find
      # the ISO and drops to a shell.
      grep -Eq 'live_kernel|linux-t2|sys_vendor' "$fixture/$platform-$cfg" && fail "the aarch64 $cfg still chooses a Mac kernel"
      grep -Eq '^\s*initrd\s' "$fixture/$platform-$cfg" || fail "the aarch64 $cfg loads no initramfs"
      grep -E '^\s*initrd\s' "$fixture/$platform-$cfg" | grep -Ev '^\s*initrd /arch/boot/aarch64/initramfs-linux-omarchy(-qcom)?\.img$' \
        && fail "an aarch64 $cfg entry loads an initramfs Ventoy can't find by name"
      if [[ $cfg == grub.cfg ]]; then
        grep -Fq 'initrd /arch/boot/aarch64/initramfs-linux-omarchy-qcom.img' "$fixture/$platform-$cfg" \
          || fail "the aarch64 $cfg Snapdragon entry does not load its literal Qualcomm initramfs for Ventoy"
      fi
      grep -Eq 'raytone-thor-linux|archlinux-thor|NVIDIA Jetson AGX Thor' "$fixture/$platform-$cfg" \
        && fail "Thor kernel entries leaked into plain aarch64 $cfg"
    else
      grep -Fq 'n1x-recovery' "$fixture/$platform-$cfg" && fail "recovery entry leaked into the $platform $cfg"
      grep -Fq 'orion' "$fixture/$platform-$cfg" && fail "Orion boot logic leaked into the $platform $cfg"
      grep -Fq 'omarchy-live.efi' "$fixture/$platform-$cfg" && fail "Snapdragon entry leaked into the $platform $cfg"
      grep -Fq 'initramfs-linux-omarchy-qcom.img' "$fixture/$platform-$cfg" && fail "Qualcomm initramfs leaked into the $platform $cfg"
      grep -Fq "if [ \"\${sys_vendor}\" == 'Apple Inc.' ]; then" "$fixture/$platform-$cfg" || fail "the x86_64 $cfg no longer boots linux-t2 on a Mac"
      # Ventoy skips an initrd path with a variable in it, as on aarch64.
      grep -E '^\s*initrd\s' "$fixture/$platform-$cfg" | grep -F '$' && fail "an x86_64 $cfg entry loads an initramfs Ventoy can't find by name"
      # Every entry that boots the live kernel loads its initramfs through
      # live_initrd.
      entries=$(grep -c 'vmlinuz-${live_kernel} ' "$fixture/$platform-$cfg")
      ((entries > 0)) && [[ $(grep -cx '\s*live_initrd' "$fixture/$platform-$cfg") == "$entries" ]] \
        || fail "an x86_64 $cfg entry boots the live kernel without live_initrd"
      # Each kernel loads its own initramfs. live_initrd is plain enough for
      # bash to run, with initrd printing the path GRUB would load.
      for kernel in linux-omarchy linux-t2; do
        # shellcheck disable=SC2034,SC2329 # used by the live_initrd under test
        chosen=$(initrd() { echo "$1"; }; eval "$(sed -n '/^function live_initrd {$/,/^}$/p' "$fixture/$platform-$cfg")"; live_kernel=$kernel; live_initrd)
        [[ $chosen == "/arch/boot/x86_64/initramfs-$kernel.img" ]] || fail "the x86_64 $cfg loads '$chosen' for $kernel"
      done
    fi
    grep -Eq '^%(AARCH64|CIX|N1X|X86)_ONLY|%LIVE_(KERNEL|INITRD)%' "$fixture/$platform-$cfg" && fail "template markers remain in $cfg"
    # Every platform boots its default at once: the installer asks whether to
    # install or try Omarchy, where Linux drives the keyboard.
    grep -Fqx 'timeout_style=hidden' "$fixture/$platform-$cfg" || fail "$cfg ($platform) shows the boot menu"
    grep -Fqx 'timeout=0' "$fixture/$platform-$cfg" || fail "$cfg ($platform) waits at the boot menu"
    grep -Fq 'omarchy.try' "$fixture/$platform-$cfg" && fail "$cfg ($platform) still has a Try Omarchy entry"
  done
  # The --cix aarch64 image boots linux-omarchy-cix with Orion SMBIOS gating and
  # omits Snapdragon and RTX Spark entries.
  cp "$src" "$fixture/cix-$cfg"
  configure_grub_platform "$fixture/cix-$cfg" aarch64 1
  sed -i -e 's|%KERNEL%|linux-omarchy-cix|g' -e 's|%BOOT_SPLASH_KERNEL_OPTIONS%|quiet |g' \
    -e 's|%KERNEL_OPTIONS%|console=tty0 acpi=nospcr initramfs_async=0|g' \
    -e 's|%INSTALL_DIR%|arch|g' -e 's|%ARCH%|aarch64|g' -e 's|%ARCHISO_UUID%|x|g' "$fixture/cix-$cfg"
  LC_ALL=C grep -Eo '%[A-Z_]+%' "$fixture/cix-$cfg" && fail "$cfg (cix) keeps an unfilled placeholder"
  if command -v grub-script-check >/dev/null; then
    grub-script-check "$fixture/cix-$cfg" || fail "$cfg (cix) is not valid GRUB script"
  else
    echo "SKIP: $cfg (cix) syntax check needs grub-script-check"
  fi
  grep -Fq 'orion-serial-debug' "$fixture/cix-$cfg" || fail "the --cix $cfg lost the Orion serial debug entry"
  grep -Fq 'clk_ignore_unused cma=512M fbcon=nodefer earlymodules=pwm_bl,linlon_dp,trilin_dpsub' "$fixture/cix-$cfg" \
    || fail "the --cix $cfg lost the Orion early display and clock options"
  grep -Fq 'vmlinuz-linux-omarchy-cix ' "$fixture/cix-$cfg" || fail "the --cix $cfg does not boot linux-omarchy-cix"
  grep -E '^\s*initrd\s' "$fixture/cix-$cfg" | grep -Ev '^\s*initrd /arch/boot/aarch64/initramfs-linux-omarchy-cix\.img$' \
    && fail "a --cix $cfg entry loads an unexpected initramfs"
  grep -Fq 'n1x-recovery' "$fixture/cix-$cfg" && fail "RTX Spark recovery leaked into the --cix $cfg"
  grep -Fq 'omarchy-live.efi' "$fixture/cix-$cfg" && fail "Snapdragon UKI leaked into the --cix $cfg"
done

# The --thor image keeps the Thor kernel entries, shows the boot menu for a few
# seconds and offers both the generic Install entry and a forced L4T entry.
for cfg in grub.cfg loopback.cfg; do
  src="$ROOT/configs/grub/$cfg"
  cp "$src" "$fixture/thor-$cfg"
  ( export OMARCHY_THOR=1; configure_grub_platform "$fixture/thor-$cfg" aarch64 )
  sed -i -e 's|%KERNEL%|linux-omarchy|g' -e 's|%BOOT_SPLASH_KERNEL_OPTIONS%|quiet |g' \
    -e 's|%KERNEL_OPTIONS%|console=tty0|g' \
    -e 's|%INSTALL_DIR%|arch|g' -e 's|%ARCH%|aarch64|g' -e 's|%ARCHISO_UUID%|x|g' "$fixture/thor-$cfg"
  grep -Eo '%[A-Z_]+%' "$fixture/thor-$cfg" && fail "$cfg (--thor) keeps an unfilled placeholder"
  if command -v grub-script-check >/dev/null; then
    grub-script-check "$fixture/thor-$cfg" || fail "$cfg (--thor) is not valid GRUB script"
  fi
  grep -Fq "regexp 'NVIDIA Jetson AGX Thor'" "$fixture/thor-$cfg" || fail "$cfg (--thor) does not match the measured Thor SMBIOS string"
  grep -Fq "menuentry \"Install\" " "$fixture/thor-$cfg" || fail "$cfg (--thor) lost the generic Install entry"
  grep -Fq 'vmlinuz-linux-omarchy ' "$fixture/thor-$cfg" || fail "$cfg (--thor) lost the generic linux-omarchy fallback"
  grep -Fq "menuentry \"Install (Jetson AGX Thor L4T kernel)\"" "$fixture/thor-$cfg" \
    || fail "$cfg (--thor) has no forced L4T kernel entry"
  grep -Fq -- "--id 'archlinux-thor'" "$fixture/thor-$cfg" || fail "$cfg (--thor) forced entry has the wrong id"
  grep -Fq 'vmlinuz-raytone-thor-linux ' "$fixture/thor-$cfg" || fail "$cfg (--thor) forced entry does not boot raytone-thor-linux"
  grep -Fq 'initrd /arch/boot/aarch64/initramfs-raytone-thor-linux.img' "$fixture/thor-$cfg" \
    || fail "$cfg (--thor) forced entry does not load the L4T initramfs"
  grep -Fq -- "--id 'archlinux-console'" "$fixture/thor-$cfg" || fail "$cfg (--thor) lost the console entry"
  grep -Fqx 'timeout=5' "$fixture/thor-$cfg" || fail "$cfg (--thor) does not show the boot menu for 5 s"
  grep -Fqx 'timeout_style=menu' "$fixture/thor-$cfg" || fail "$cfg (--thor) keeps the boot menu hidden"
  # Every Thor entry blacklists the PSEQ RTC: its driver registers rtc0 about
  # 12 s into boot and sets the clock from the unset RTC (1970).
  while IFS= read -r thor_line; do
    [[ $thor_line == *'module_blacklist=nvvrs-pseq-rtc,nvvrs_pseq_rtc'* ]] \
      || fail "$cfg (--thor) Thor kernel entry does not blacklist the PSEQ RTC"
  done < <(grep -F 'vmlinuz-raytone-thor-linux ' "$fixture/thor-$cfg")
done
[[ -f "$ROOT/configs/airootfs/etc/modprobe.d/blacklist-nvvrs-pseq-rtc.conf" ]] \
  || fail "the live root does not ship the PSEQ RTC blacklist"
grep -qx 'blacklist nvvrs-pseq-rtc' "$ROOT/configs/airootfs/etc/modprobe.d/blacklist-nvvrs-pseq-rtc.conf" \
  || fail "the live PSEQ RTC blacklist does not name nvvrs-pseq-rtc"

# --- arm64 archiso patch still applies to the pinned submodule ---------------
if have_archiso; then
  cp "$ROOT/archiso/archiso/mkarchiso" "$fixture/mkarchiso"
  patch --batch --forward --fuzz=0 --dry-run "$fixture/mkarchiso" <"$ROOT/builder/archiso-v87-aarch64-grub.patch" >/dev/null \
    || fail "archiso arm64 GRUB patch no longer applies to the pinned submodule"
fi

# The device tree entry is the default only where the processor is a Snapdragon:
# every other machine on the same image boots the kernel directly.
grub="$ROOT/configs/grub/grub.cfg"
grep -Fq 'smbios --type 4 --get-string 7 --set cpu_maker' "$grub" || fail "GRUB does not ask the firmware who made the processor"
[[ $(grep -c 'default=archlinux-uki' "$grub") == $(grep -B1 'default=archlinux-uki' "$grub" | grep -c "regexp '") ]] \
  || fail "the device tree entry is the default on a machine that is not a Snapdragon"

# --- manifest filter -----------------------------------------------------------
source "$ROOT/builder/aarch64-package-filter.sh"
result=$(filter_aarch64_packages linux-omarchy linux linux-headers linux-omarchy linux-omarchy-headers amd-ucode broadcom-wl-dkms amdsmi rocminfo rocm-smi-lib linux-omarchy-nvidia-580xx linux-omarchy-openrazer openrazer-driver tzupdate lib32-nvidia-utils dell-xps13-sidecar-amps linux-firmware-cirrus-dx13260 apple-bcm-firmware-fetcher facetimehd-dkms facetimehd-firmware-fetcher superwhisper-bin mise-bin nvim vi obs-studio yay-debug hyprland omarchy-dev 2>/dev/null | tr '\n' ' ')
[[ $result == "linux-omarchy linux-omarchy-headers linux-omarchy linux-omarchy-headers tzupdate superwhisper-bin mise-bin neovim ex-vi-compat hyprland omarchy-dev " ]] || fail "manifest filter produced: $result"
# The RTX Spark list names linux-omarchy, and keeps the name.
result=$(filter_aarch64_packages linux-omarchy linux-omarchy linux-omarchy-headers 2>/dev/null | paste -sd' ')
[[ $result == "linux-omarchy linux-omarchy-headers" ]] || fail "linux-omarchy lost its name on its own image: $result"
# The Dell XPS 16's RTX Spark haptic touchpad installs it (omacom/omarchy#20108);
# it is an any-architecture package, so the mirror must carry it.
result=$(filter_aarch64_packages linux-omarchy dell-xps-touchpad-haptics 2>/dev/null)
[[ $result == dell-xps-touchpad-haptics ]] || fail "the RTX Spark haptic touchpad package is dropped from aarch64: '$result'"
# CIX builds swap linux-omarchy for linux-omarchy-cix and drop packages locked
# to linux-omarchy while keeping panfrost Vulkan support.
result=$(filter_aarch64_packages linux-omarchy-cix linux-omarchy linux-omarchy-headers linux-omarchy-nvidia-open linux-omarchy-v4l2loopback microsoft-surface-laptop-8-support vulkan-panfrost 2>/dev/null | paste -sd' ')
[[ $result == "linux-omarchy-cix linux-omarchy-cix-headers vulkan-panfrost" ]] \
  || fail "CIX manifest filter produced: $result"
result=$(filter_aarch64_packages linux-omarchy linux-omarchy-nvidia-open linux-omarchy-v4l2loopback microsoft-surface-laptop-8-support 2>/dev/null | paste -sd' ')
[[ $result == "linux-omarchy-nvidia-open linux-omarchy-v4l2loopback microsoft-surface-laptop-8-support" ]] \
  || fail "plain aarch64 manifest filter dropped linux-omarchy packages: $result"

# Jetson AGX Thor: a --thor image swaps linux-firmware for the splits without
# linux-firmware-nvidia, while the NVIDIA platform lists keep naming it.
expected_splits="linux-firmware-amd linux-firmware-amdgpu linux-firmware-atheros linux-firmware-broadcom linux-firmware-cirrus linux-firmware-intel linux-firmware-mediatek linux-firmware-other linux-firmware-radeon linux-firmware-realtek linux-firmware-ti linux-firmware-whence"
splits_file=$(grep -Ev '^[[:space:]]*(#|$)' "$ROOT/builder/thor/linux-firmware-splits" | paste -sd' ')
[[ $splits_file == "$expected_splits" ]] || fail "builder/thor/linux-firmware-splits changed: $splits_file"
result=$(filter_aarch64_packages linux-omarchy linux-firmware 2>/dev/null | paste -sd' ')
[[ $result == "linux-firmware" ]] || fail "plain aarch64 manifest filter changed linux-firmware: $result"
result=$(OMARCHY_THOR=1 filter_aarch64_packages linux-omarchy linux-firmware linux-firmware-nvidia 2>/dev/null | paste -sd' ')
[[ $result == "$expected_splits linux-firmware-nvidia" ]] || fail "Thor manifest filter produced: $result"
result=$(filter_aarch64_packages raytone-thor-linux linux linux-headers linux-firmware linux-omarchy-nvidia-open 2>/dev/null | paste -sd' ')
[[ $result == "raytone-thor-linux $expected_splits" ]] || fail "Thor kernel manifest filter produced: $result"
grep -Fq -- "install -Dm0644 /builder/thor/linux-firmware-splits" "$ROOT/builder/build-iso.sh" \
  || fail "the --thor build does not stage the linux-firmware splits marker"
grep -Fq 'FIRMWARE_SPLITS_FILE = Path("/usr/share/omarchy-iso/linux-firmware-splits")' \
  "$ROOT/configs/airootfs/usr/share/omarchy-iso/orchestrator/archinstall_adapter.py" \
  || fail "the installer does not read the linux-firmware splits marker"

# --thor stores the live root and the Try layer as xz squashfs (the L4T kernel
# has SQUASHFS_XZ and no SQUASHFS_ZSTD); every other image keeps zstd.
image_opts_block=$(sed -n '/^airootfs_zstd_level=19$/,/^fi$/p' "$ROOT/configs/profiledef.sh")
[[ -n $image_opts_block ]] || fail "profiledef has no airootfs image options block"
thor_image_opts=$(OMARCHY_THOR=1 OMARCHY_FAST_COMPRESSION=0; eval "$image_opts_block"; printf '%s' "${airootfs_image_tool_options[*]}")
[[ $thor_image_opts == "-comp xz -b 1M"* ]] || fail "the --thor live root is not xz squashfs: $thor_image_opts"
[[ $thor_image_opts == *zstd* ]] && fail "the --thor live root still mentions zstd: $thor_image_opts"
plain_image_opts=$(OMARCHY_FAST_COMPRESSION=0; eval "$image_opts_block"; printf '%s' "${airootfs_image_tool_options[*]}")
[[ $plain_image_opts == "-comp zstd -Xcompression-level 19"* ]] || fail "the plain live root changed compression: $plain_image_opts"
grep -Fq 'mksquashfs "$work/sfs" "$output" -comp xz' "$ROOT/builder/build-root-image.sh" \
  || fail "the --thor root image is not built as xz squashfs"
grep -Fq 'try_sfs_comp_opts=(-comp xz)' "$ROOT/builder/build-try-layer.sh" \
  || fail "the --thor Try layer is not built as xz squashfs"

grep -Fq -- '-e "OMARCHY_RUNTIME_PACKAGE=${OMARCHY_RUNTIME_PACKAGE:-}"' "$ROOT/bin/omarchy-iso-make" \
  || fail "the Omarchy package pair cannot be overridden for a --local-source build"

# --- RTX Spark packages ----------------------------------------------------------------
grep -Fq 'OMARCHY_PLATFORM' "$ROOT/builder/build-omarchy-packages.sh" \
  && fail "the local package build still passes a platform no recipe reads"
grep -Fq 'lacks $required, which an aarch64 install needs' "$ROOT/builder/build-iso.sh" \
  || fail "aarch64 builds do not verify the settings package keeps the Limine drop-ins"
grep -Fq 'depend = limine-mkinitcpio-hook' "$ROOT/builder/build-iso.sh" \
  && fail "RTX Spark builds still require the aarch64 runtime to depend on Limine"
grep -Fq 'pacman -Qqp "$archive"' "$ROOT/builder/build-iso.sh" \
  || fail "the offline mirror does not carry every package in the platform bundle"
grep -Fq 'archlinuxarm-keyring limine limine-mkinitcpio-hook limine-snapper-sync snapper pciutils' "$ROOT/builder/build-iso.sh" \
  || fail "the offline mirror lacks the Limine/Snapper stack the installer adds"
grep -Fq '"${base_pkg_lists[@]}" "${platform_lists[@]}"' "$ROOT/builder/build-iso.sh" \
  || fail "the offline mirror does not carry every platform's own packages"
# What the ISO ships is looked up in the same repositories the mirror was
# downloaded from: on aarch64 that is the bundle and Arch Linux ARM, which the
# x86_64 config does not name. The builder's own lookup, run against the
# aarch64 config's repositories synced, one package in the bundle and one in
# Arch Linux ARM's own repository.
sync_db() { # repository, and the package it holds, if any
  mkdir -p "$fixture/offlinedb/sync" "$fixture/repo-$1"
  if [[ -n ${2:-} ]]; then
    mkdir -p "$fixture/repo-$1/$2-1.0-1"
    printf '%%FILENAME%%\n%s-1.0-1-aarch64.pkg.tar.zst\n\n%%NAME%%\n%s\n\n%%VERSION%%\n1.0-1\n\n%%ARCH%%\naarch64\n\n' "$2" "$2" \
      >"$fixture/repo-$1/$2-1.0-1/desc"
  fi
  ls "$fixture/repo-$1" | bsdtar -czf "$fixture/offlinedb/sync/$1.db" -C "$fixture/repo-$1" -T -
}
for repo in $(sed -n 's/^\[\(.*\)\]$/\1/p' "$ROOT/configs/pacman-online-aarch64-edge.conf" | grep -vx options); do
  sync_db "$repo"
done
sync_db platform bundle-only
sync_db alarm alarm-only
lookup=$(sed -n '/^if ! installable_files="\$($/,/^fi$/p' "$ROOT/builder/build-iso.sh")
[[ -n $lookup ]] || fail "the builder no longer looks up what an install can ask for"
lookup=${lookup//\/tmp\/offlinedb/$fixture/offlinedb}
lookup=${lookup//\/configs\//$ROOT/configs/}
# shellcheck disable=SC2034,SC2154 # the lookup run through eval reads these and sets installable_files
installable=$(
  online_pacman_conf=$ROOT/configs/pacman-online-aarch64-edge.conf
  target_packages=(bundle-only alarm-only)
  eval "$lookup" 2>/dev/null
  printf '%s\n' "$installable_files" | sort | paste -sd' '
) || true
[[ $installable == 'alarm-only-1.0-1-aarch64.pkg.tar.zst bundle-only-1.0-1-aarch64.pkg.tar.zst' ]] \
  || fail "an aarch64 build looks up what it ships in other repositories than it downloaded from: '$installable'"

# The boot-time mirror check (omarchy-mirror-verify.service) runs the
# builder's checksum list before anything formats a disk. validate_boot reads
# archlinuxarm-keyring's signature off the shipped mirror after the image is
# written, so a damaged signature has to fail that check, not the finished
# install. The builder's own list, over a shipped mirror whose keyring
# signature is then damaged.
sums_block=$(sed -n '/^mirror_files() {$/,/^}$/p; /^write_mirror_checksums() {$/,/^}$/p' "$ROOT/builder/build-iso.sh")
[[ -n $sums_block ]] || fail "the builder no longer checksums the shipped mirror"
shipped_mirror=$fixture/shipped-mirror
mkdir -p "$shipped_mirror" "$fixture/sums-cache/airootfs/usr/share/omarchy-iso"
for file in archlinuxarm-keyring-20240419-1-any.pkg.tar.xz{,.sig} linux-firmware-1-1-any.pkg.tar.zst{,.sig} \
  omarchy-local-1-1-any.pkg.tar.zst offline.db.tar.gz; do
  echo "$file" >"$shipped_mirror/$file"
done
printf '%s\n' archlinuxarm-keyring-20240419-1-any.pkg.tar.xz linux-firmware-1-1-any.pkg.tar.zst \
  omarchy-local-1-1-any.pkg.tar.zst >"$fixture/shipped.list"
# shellcheck disable=SC2034 # read by the block run through eval
(
  offline_mirror_dir=$shipped_mirror shipped_list=$fixture/shipped.list build_cache_dir=$fixture/sums-cache
  eval "$sums_block"
  write_mirror_checksums "$shipped_mirror" >/dev/null
) || fail "the builder's mirror checksum list did not run"
shipped_sums=$fixture/sums-cache/airootfs/usr/share/omarchy-iso/offline-mirror.b3
(cd "$shipped_mirror" && b3sum --no-mmap --num-threads 1 --check --quiet "$shipped_sums") \
  || fail "an intact shipped mirror fails its own checksums"
echo damaged >>"$shipped_mirror/archlinuxarm-keyring-20240419-1-any.pkg.tar.xz.sig"
(cd "$shipped_mirror" && b3sum --no-mmap --num-threads 1 --check --quiet "$shipped_sums") >/dev/null 2>&1 \
  && fail "a damaged archlinuxarm-keyring signature passes the boot-time mirror check"

# --- one image for every board ------------------------------------------------
# linux-omarchy and nothing else, and nothing that asks which board the image
# is for.
[[ ! -e $ROOT/builder/linux-aarch64-live.sh ]] || fail "the build still carries Arch Linux ARM's kernel as a live kernel"
grep -Fq "ERROR: aarch64 builds boot linux-omarchy" "$ROOT/builder/build-iso.sh" || fail "an aarch64 build accepts another kernel"
grep -Fq -- '--dev-ssh is only for aarch64 images' "$ROOT/builder/build-iso.sh" \
  || fail "a dev key would reach an x86_64 image"
grep -Fq 'kernel_options="console=tty0 acpi=nospcr initramfs_async=0"' "$ROOT/builder/build-iso.sh" \
  || fail "the RTX Spark firmware's serial console would take the console from the panel"
# Without a bundle the [platform] repo must go: pacman refuses a repo it cannot sync.
strip=$(grep -F "awk '/^\\[platform\\]$/" "$ROOT/builder/build-iso.sh" | sed -E "s/.*awk '([^']*)'.*/\1/")
[[ -n $strip ]] || fail "builds without a bundle keep the [platform] repo"
stripped=$(awk "$strip" "$ROOT/configs/pacman-online-aarch64-stable.conf" | grep -E '^\[' | paste -sd' ')
[[ $stripped == '[options] [omarchy] [core] [extra] [alarm] [aur]' ]] || fail "repositories without a bundle are wrong: $stripped"
# The entrypoint's contract, checked by running it up to its first refusal.
make_refuses() { # expected message, then arguments
  local want=$1 out; shift
  out=$(cd "$ROOT" && bash bin/omarchy-iso-make "$@" 2>&1) && fail "omarchy-iso-make $* was accepted"
  grep -Fq -- "$want" <<<"$out" || fail "omarchy-iso-make $*: expected '$want', got: $out"
}
make_refuses 'package directory not found' --arch aarch64 --rc --package-dir /nonexistent
make_refuses 'package directory not found' --arch aarch64 --edge --package-dir /nonexistent
make_refuses 'package directory not found' --cix --edge --package-dir /nonexistent
make_refuses '--cix builds an aarch64 image' --cix --arch x86_64
make_refuses 'cannot be combined' --snapdragon --cix
make_refuses 'Unknown option: --kernel' --arch aarch64 --edge --kernel linux-aarch64
make_refuses 'only valid with --arch aarch64' --package-dir /tmp
make_refuses 'Unknown option: --platform' --arch aarch64 --platform n1x --edge
make_refuses '--thor builds an aarch64 image' --thor --arch x86_64
make_refuses '--thor cannot be combined' --arch aarch64 --thor --cix
make_refuses '--thor cannot be combined' --arch aarch64 --thor --snapdragon
make_refuses '--local-source is not supported' --arch aarch64 --thor --local-source /nonexistent /nonexistent

# The live UKI that carries the Snapdragon laptops' device trees, since their
# firmware provides none. Only the Snapdragon image builds one, and only it
# carries their firmware and its tools.
uki="$ROOT/builder/qualcomm/live-uki.sh"
bash -n "$uki"
grep -Fq '    arch_packages+=(systemd-ukify systemd-stub-omarchy linux-firmware-qcom qcom-firmware-extract)' "$ROOT/builder/build-iso.sh" \
  || fail "the Snapdragon live image lacks ukify or the Snapdragon firmware tools"
grep -Eq 'qcom|ukify|systemd-stub' < <(grep -E '^  arch_packages=\("\$OMARCHY_KERNEL" archlinuxarm-keyring ' "$ROOT/builder/build-iso.sh") \
  && fail "the plain aarch64 live image carries the Snapdragon firmware or tools"
# Each Snapdragon block, from its if to the fi at the same indentation.
snapdragon_blocks=$(awk '
  !indent && /^ *if \[\[ -n \$OMARCHY_SNAPDRAGON \]\]; then$/ { match($0, /^ */); indent = RLENGTH + 1 }
  indent { print; if ($0 ~ "^ {" indent - 1 "}fi$") indent = 0 }
' "$ROOT/builder/build-iso.sh")
for gated in 'live-uki.sh "$build_cache_dir' 'early-startup "$build_cache_dir' 'omarchy-live-dsp "$build_cache_dir' \
  'source /builder/qcom-oem-firmware.sh' 'bash /builder/qualcomm/stage-medium-firmware.sh'; do
  (( $(grep -Fc -- "$gated" <<<"$snapdragon_blocks") > 0 )) || fail "$gated is not limited to the Snapdragon image"
  (( $(grep -Fc -- "$gated" "$ROOT/builder/build-iso.sh") == $(grep -Fc -- "$gated" <<<"$snapdragon_blocks") )) \
    || fail "$gated also runs outside the Snapdragon image"
done
# The Orion live display hook is staged only inside OMARCHY_CIX blocks.
cix_blocks=$(awk '
  !indent && /^ *if \[\[ -n \$OMARCHY_CIX \]\]; then$/ { match($0, /^ */); indent = RLENGTH + 1 }
  indent { print; if ($0 ~ "^ {" indent - 1 "}fi$") indent = 0 }
' "$ROOT/builder/build-iso.sh")
(( $(grep -Fc -- 'radxa/live-display-install' <<<"$cix_blocks") > 0 )) || fail "Orion live display hook is not gated on OMARCHY_CIX"
(( $(grep -Fc -- 'radxa/live-display-install' "$ROOT/builder/build-iso.sh") == $(grep -Fc -- 'radxa/live-display-install' <<<"$cix_blocks") )) \
  || fail "Orion live display hook runs outside OMARCHY_CIX"
# The UKI is built in the image's customize step, once pacstrap has made the
# kernel and initramfs it wraps: the builder's own lines, run against the live
# root's customize_airootfs.sh.
insert_uki=$(sed -n '/^    customize="\$build_cache_dir\/airootfs\/root\/customize_airootfs.sh"$/,/ "\$customize"$/p' "$ROOT/builder/build-iso.sh")
[[ $(wc -l <<<"$insert_uki") == 3 ]] || fail "the builder no longer adds the live UKI step to customize_airootfs.sh: $insert_uki"
mkdir -p "$fixture/cache/airootfs/root"
live_customize="$fixture/cache/airootfs/root/customize_airootfs.sh"
cp "$ROOT/configs/airootfs/root/customize_airootfs.sh" "$live_customize"
(build_cache_dir="$fixture/cache" OMARCHY_KERNEL=linux-omarchy; eval "$insert_uki") || fail "the live UKI step does not go into customize_airootfs.sh"
bash -n "$live_customize" || fail "customize_airootfs.sh is not valid bash with the live UKI step"
uki_line=$(grep -nx 'bash /root/qualcomm-live-uki.sh linux-omarchy' "$live_customize" | cut -d: -f1 || true)
[[ -n $uki_line ]] || fail "the live UKI is not told which kernel to wrap"
[[ $(sed -n "$((uki_line + 1))p" "$live_customize") == 'rm -f /root/qualcomm-live-uki.sh' ]] || fail "the live UKI script stays in the image"
# After set -euo pipefail, so a failed UKI fails the build, and before
# anything that can end the script early.
(( $(grep -nx 'set -euo pipefail' "$live_customize" | head -1 | cut -d: -f1) < uki_line )) || fail "the live UKI step runs before set -euo pipefail"
first_exit=$(grep -nE '^[^#]*\bexit\b' "$live_customize" | head -1 | cut -d: -f1 || true)
[[ -z $first_exit ]] || (( uki_line < first_exit )) || fail "customize_airootfs.sh can exit before the live UKI is built"
# Nothing else in the script changes.
diff <(sed '/live UKI\.$/d; /qualcomm-live-uki\.sh/d' "$live_customize" | cat -s) <(cat -s "$ROOT/configs/airootfs/root/customize_airootfs.sh") >/dev/null \
  || fail "adding the live UKI step changed the rest of customize_airootfs.sh"
printf '#!/bin/bash\necho no strict mode\n' >"$live_customize"
# shellcheck disable=SC2034 # read by the step run through eval
(build_cache_dir="$fixture/cache" OMARCHY_KERNEL=linux-omarchy; eval "$insert_uki") 2>/dev/null \
  && fail "the live UKI step was added to a customize_airootfs.sh without set -euo pipefail"
grep -Fq -- '--devicetree-auto=$dtb' "$uki" || fail "the live UKI carries no device trees"
grep -Fq '*-el2.dtb' "$uki" || fail "EL2 device trees, which share hardware ids with their base trees, are not left out"
# A kernel that ships no Snapdragon device trees gets no UKI, and the build goes on.
if [[ ! -d /boot/dtbs/linux-omarchy/qcom ]]; then
  out=$(bash "$uki" linux-omarchy) || fail "a kernel without Snapdragon device trees stops the build"
  grep -Fq 'ships no Windows-on-ARM device trees' <<<"$out" || fail "a missing live UKI is not explained: $out"
fi
grep -Fq 'chainloader /%INSTALL_DIR%/boot/%ARCH%/omarchy-live.efi' "$ROOT/configs/grub/grub.cfg" && fail "GRUB still chainloads omarchy-live.efi instead of linux + initrd (breaks Ventoy)"
grep -Fq "linux /%INSTALL_DIR%/boot/%ARCH%/omarchy-live.efi" "$ROOT/configs/grub/grub.cfg" || fail "GRUB grub.cfg does not boot omarchy-live.efi with linux"
grep -Fq "initrd /%INSTALL_DIR%/boot/%ARCH%/initramfs-%KERNEL%-qcom.img" "$ROOT/configs/grub/grub.cfg" || fail "GRUB grub.cfg does not load the Qualcomm initramfs separately"
live_uki_line=$(grep -F 'linux /%INSTALL_DIR%/boot/%ARCH%/omarchy-live.efi' "$ROOT/configs/grub/grub.cfg")
grep -Fq 'omarchy.qcom_early=1' <<<"$live_uki_line" || fail "the live UKI does not enable early Qualcomm startup"
grep -Fq 'modprobe.blacklist=qcom_q6v5_pas' <<<"$live_uki_line" || fail "the live UKI must protect the legacy path from automatic DSP startup"
grep -Fq ' iommu.passthrough=0 ' <<<"$live_uki_line" || fail "the live UKI entry leaves device memory access untranslated"
grep -Fq '%BOOT_SPLASH_KERNEL_OPTIONS%%KERNEL_OPTIONS%' <<<"$live_uki_line" || fail "the live UKI entry does not pin the panel console"
grep -Fqx 'dtb_dir=/boot/dtbs/$1/qcom' "$uki" || fail "the live UKI does not take the device trees the kernel keeps under its own name"
# mkarchiso copies the UKI onto the ISO only with this patch, applied after the GRUB one.
if have_archiso; then
  cp "$ROOT/archiso/archiso/mkarchiso" "$fixture/mkarchiso-qualcomm"
  patch --batch --forward --fuzz=0 "$fixture/mkarchiso-qualcomm" <"$ROOT/builder/archiso-v87-aarch64-grub.patch" >/dev/null \
    && patch --batch --forward --fuzz=0 "$fixture/mkarchiso-qualcomm" <"$ROOT/builder/archiso-v87-aarch64-boot-efi.patch" >/dev/null \
    || fail "the archiso patch that copies the live UKI no longer applies to the pinned submodule"
  grep -Fq 'install -m 0644 -- "${uki}" "${isofs_dir}/${install_dir}/boot/${arch}/"' "$fixture/mkarchiso-qualcomm" \
    || fail "the patched mkarchiso does not copy the live UKI"
fi
grep -Fq 'patch --batch --forward --fuzz=0 "$mkarchiso_command" </builder/archiso-v87-aarch64-boot-efi.patch' "$ROOT/builder/build-iso.sh" \
  || fail "aarch64 builds do not patch mkarchiso to copy the live UKI"
# The installer asks the runtime's own detector which board it is on.
grep -Fq 'install -Dm0644 "$hw_platform" "$build_cache_dir/airootfs/usr/share/omarchy-iso/omarchy-hw-platform"' "$ROOT/builder/build-iso.sh" \
  || fail "the image does not carry the runtime's platform detector"
# A packaged runtime links /usr/share/omarchy/bin/* to /usr/bin, so the link
# extracted on its own points nowhere.
grep -Fq 'hw_platform=/tmp/omarchy-pkglists/usr/bin/omarchy-hw-platform' "$ROOT/builder/build-iso.sh" \
  || fail "a build from published packages reads the detector through its link"

# --- package sources ---------------------------------------------------------------
# Arch Linux ARM's packages come from Omarchy's own mirror of them: for the
# offline mirror, for the build container, and for the installed system.
servers=$(cat "$ROOT"/configs/pacman-online-aarch64-*.conf | grep -E '^Server' | grep -v 'file:///packages' | sort -u)
grep -vq 'omarchy\.org/' <<<"$servers" && fail "an aarch64 build downloads from outside Omarchy: $(grep -v 'omarchy\.org/' <<<"$servers")"
grep -Fq 'Server = https://arm-mirror.omarchy.org/$arch/$repo' <<<"$servers" || fail "aarch64 builds do not use Omarchy's Arch Linux ARM mirror"
grep -Fq '>/etc/pacman.d/mirrorlist' "$ROOT/builder/build-iso.sh" || fail "the build container keeps the mirror its image came with"
grep -Fq '{"url": "https://arm-mirror.omarchy.org/$arch/$repo"}' "$ROOT/configs/airootfs/root/configurator" \
  || fail "an installed aarch64 system is not pointed at Omarchy's mirror"
if grep -rn 'mirror\.archlinuxarm\.org' "$ROOT/bin" "$ROOT/builder" "$ROOT/configs" >/dev/null; then
  fail "something still names Arch Linux ARM's own mirror"
fi

# --- recovery entry --------------------------------------------------------------
grep -Fq "grep -qw 'omarchy.n1x_recovery=1' /proc/cmdline" "$ROOT/configs/airootfs/root/.automated_script.sh" \
  || fail "the RTX Spark recovery entry would start the installer"

# --- DEV ONLY: RTX Spark debug SSH -------------------------------------------------------
dev_ssh="$ROOT/builder/n1x-dev-ssh/omarchy-n1x-dev-ssh"
grep -Fq 'install -Dm0755 /builder/n1x-dev-ssh/omarchy-n1x-dev-ssh' "$ROOT/builder/build-iso.sh" || fail "--dev-ssh builds do not stage the dev SSH script"
# The dev key is opt-in: only the --dev-ssh flag stages it.
dev_block=$(awk '/^if \[\[ -n \$\{OMARCHY_N1X_DEV_SSH:-\} \]\]; then$/,/^fi$/' "$ROOT/builder/build-iso.sh")
grep -Fq 'n1x-dev-ssh' <<<"$dev_block" || fail "dev SSH staging is not gated on OMARCHY_N1X_DEV_SSH"
[[ $(grep -c 'n1x-dev-ssh/' "$ROOT/builder/build-iso.sh") == $(grep -c 'n1x-dev-ssh/' <<<"$dev_block") ]] \
  || fail "dev SSH files are staged outside the --dev-ssh block"
grep -Fq -- '-e "OMARCHY_N1X_DEV_SSH=${N1X_DEV_SSH_KEY:+1}"' "$ROOT/bin/omarchy-iso-make" || fail "--dev-ssh does not reach the build container"
grep -Fq -- '-v "$N1X_DEV_SSH_KEY:/dev-ssh/authorized_keys:ro"' "$ROOT/bin/omarchy-iso-make" || fail "--dev-ssh does not hand the builder's key to the build"
grep -Fq -- '${N1X_DEV_SSH_KEY:+-devssh}' "$ROOT/bin/omarchy-iso-make" || fail "dev images are not named apart from normal ones"
grep -Fq 'file_permissions["/usr/local/sbin/omarchy-n1x-dev-ssh"]="0:0:755"' "$ROOT/builder/build-iso.sh" || fail "dev SSH script would lose its exec bit"
grep -Fq 'multi-user.target.wants/omarchy-n1x-dev-ssh.service' "$ROOT/builder/build-iso.sh" || fail "dev SSH unit is not enabled on the live ISO"
[[ ! -e $ROOT/builder/n1x-dev-ssh/authorized_keys ]] || fail "a dev SSH key is baked into the sources"
ssh-keygen -q -t ed25519 -N '' -C omarchy-iso-test -f "$fixture/devkey"
mkdir -p "$fixture/target/etc"
for run in 1 2; do
  OMARCHY_N1X_DEV_SSH_KEYS="$fixture/devkey.pub" bash "$dev_ssh" --target "$fixture/target" \
    || fail "dev SSH --target run $run failed"
done
[[ $(stat -c %a "$fixture/target/root/.ssh") == 700 && $(stat -c %a "$fixture/target/root/.ssh/authorized_keys") == 600 ]] \
  || fail "dev SSH wrote loose permissions"
cmp -s "$fixture/target/root/.ssh/authorized_keys" "$fixture/devkey.pub" || fail "dev SSH key is not authorized exactly once for root"
grep -Fqx 'PasswordAuthentication no' "$fixture/target/etc/ssh/sshd_config.d/05-omarchy-n1x-dev-ssh.conf" || fail "dev SSH leaves password login on"
grep -Fqx 'PermitRootLogin prohibit-password' "$fixture/target/etc/ssh/sshd_config.d/05-omarchy-n1x-dev-ssh.conf" || fail "dev SSH root login is not key-only"
[[ ! -e $fixture/target/root/authorized_keys ]] || fail "--target must not stage installer keys"
# sshd keeps the first value it reads; the drop-in must sort before releng's.
for dropin in "$ROOT"/archiso/configs/releng/airootfs/etc/ssh/sshd_config.d/*.conf; do
  [[ -e $dropin ]] || continue
  [[ 05-omarchy-n1x-dev-ssh.conf < ${dropin##*/} ]] || fail "dev SSH drop-in sorts after releng's ${dropin##*/}"
done
bash "$dev_ssh" --target "$fixture/missing" 2>/dev/null && fail "dev SSH accepted a target that is not a root filesystem"

# --- default package set -----------------------------------------------------
# aarch64 composes the runtime's default sets the way omarchy-pkg-defaults does:
# the plain one, and one for each platform the installer may find itself on.
mkdir -p "$fixture/lists"
printf '%s\n' '# base' base-one gliff superwhisper-bin base-two >"$fixture/lists/omarchy-base.packages"
printf '%s\n' '# aarch64' zram-generator rtkit base-one >"$fixture/lists/omarchy-aarch64.packages"
printf '%s\n' '# x86_64 only' gliff superwhisper-bin >"$fixture/lists/omarchy-x86_64-only.packages"
printf '%s\n' '# n1x' linux-omarchy rtkit >"$fixture/lists/omarchy-aarch64-n1x.packages"
printf '%s\n' '# qualcomm' vulkan-freedreno >"$fixture/lists/omarchy-aarch64-qualcomm.packages"
printf '%s\n' '# apple' asahi-audio >"$fixture/lists/omarchy-aarch64-apple.packages"
printf '%s\n' '# googlebook' omarchy-googlebook-boot >"$fixture/lists/omarchy-aarch64-googlebook.packages"
# shellcheck disable=SC2034,SC2154 # the builder lines run through eval read these and set platform_base_dir and platform_lists
composed=$(
  base_pkg_lists=("$fixture/lists/omarchy-base.packages")
  OMARCHY_ARCH=aarch64 OMARCHY_SNAPDRAGON=1
  eval "$(sed -n '/^# aarch64 takes the runtime/,/^fi$/p' "$ROOT/builder/build-iso.sh")" 2>/dev/null
  cat "${base_pkg_lists[0]}"
  echo "--"
  cat "$platform_base_dir/omarchy-base.aarch64-n1x.packages"
  echo "--"
  cat "$platform_base_dir/omarchy-base.aarch64-qualcomm.packages"
  echo "--"
  ls "$platform_base_dir"
  echo "--"
  printf '%s\n' "${platform_lists[@]##*/}"
)
[[ $composed == $'base-one\nbase-two\nzram-generator\nrtkit\n--\nbase-one\nbase-two\nzram-generator\nrtkit\nlinux-omarchy\n--\nbase-one\nbase-two\nzram-generator\nrtkit\nvulkan-freedreno\n--\nomarchy-base.aarch64-n1x.packages\nomarchy-base.aarch64-qualcomm.packages\n--\nomarchy-aarch64-n1x.packages\nomarchy-aarch64-qualcomm.packages' ]] \
  || fail "aarch64 does not get the base list plus its architecture's additions, and one set per platform apart from Apple Silicon and Googlebooks: $composed"
# The plain aarch64 image installs no Snapdragon laptop, so it carries no
# Qualcomm set and none of the firmware that set pulls into the mirror.
composed=$(
  base_pkg_lists=("$fixture/lists/omarchy-base.packages")
  OMARCHY_ARCH=aarch64
  eval "$(sed -n '/^# aarch64 takes the runtime/,/^fi$/p' "$ROOT/builder/build-iso.sh")" 2>/dev/null
  ls "$platform_base_dir"
  echo "--"
  printf '%s\n' "${platform_lists[@]##*/}"
)
[[ $composed == $'omarchy-base.aarch64-n1x.packages\n--\nomarchy-aarch64-n1x.packages' ]] \
  || fail "the plain aarch64 image carries the Snapdragon or Googlebook set: $composed"
# The --cix image installs CIX Sky1 boards only, so it omits N1x/GB10/Qualcomm
# platform sets while keeping omarchy-aarch64.packages and omarchy-other-aarch64.packages.
# shellcheck disable=SC2034,SC2154 # the builder lines run through eval read these and set platform_base_dir and platform_lists
composed=$(
  base_pkg_lists=("$fixture/lists/omarchy-base.packages")
  OMARCHY_ARCH=aarch64 OMARCHY_CIX=1
  eval "$(sed -n '/^# aarch64 takes the runtime/,/^fi$/p' "$ROOT/builder/build-iso.sh")" 2>/dev/null
  ls "$platform_base_dir"
  echo "--"
  printf '%s\n' "${platform_lists[@]}"
)
[[ $composed == $'\n--' || $composed == '--' ]] \
  || fail "the --cix image carried non-CIX platform sets: $composed"
# shellcheck disable=SC2034 # read by the builder lines run through eval
composed=$(
  rm "$fixture/lists"/omarchy-aarch64*.packages "$fixture/lists/omarchy-x86_64-only.packages"
  base_pkg_lists=("$fixture/lists/omarchy-base.packages")
  OMARCHY_ARCH=aarch64
  eval "$(sed -n '/^# aarch64 takes the runtime/,/^fi$/p' "$ROOT/builder/build-iso.sh")" 2>/dev/null
  cat "${base_pkg_lists[0]}"
  ls "$platform_base_dir"
)
[[ $composed == $'base-one\ngliff\nsuperwhisper-bin\nbase-two' ]] \
  || fail "a runtime without the platform lists keeps its base list: $composed"

# aarch64-only optional hardware packages (install/omarchy-other-aarch64.packages)
# join the offline mirror on aarch64 builds and stay out of x86_64 builds.
grep -Fq 'omarchy-other-aarch64.packages' "$ROOT/builder/build-iso.sh" \
  || fail "build-iso.sh does not extract omarchy-other-aarch64.packages"
printf '%s\n' '# aarch64 optional' anduril-bluechip-support >"$fixture/lists/omarchy-other-aarch64.packages"
# shellcheck disable=SC2034 # read by the builder lines run through eval
other_aarch64=$(
  base_pkg_lists=("$fixture/lists/omarchy-base.packages" "$fixture/lists/omarchy-other.packages")
  OMARCHY_ARCH=aarch64
  eval "$(sed -n '/^# aarch64 takes the runtime/,/^fi$/p' "$ROOT/builder/build-iso.sh")" 2>/dev/null
  printf '%s\n' "${base_pkg_lists[@]##*/}"
)
[[ $other_aarch64 == $'omarchy-aarch64-base.packages\nomarchy-other.packages\nomarchy-other-aarch64.packages' ]] \
  || fail "aarch64 does not include omarchy-other-aarch64.packages: $other_aarch64"
# shellcheck disable=SC2034 # read by the builder lines run through eval
other_x86=$(
  base_pkg_lists=("$fixture/lists/omarchy-base.packages" "$fixture/lists/omarchy-other.packages")
  OMARCHY_ARCH=x86_64
  eval "$(sed -n '/^# aarch64 takes the runtime/,/^fi$/p' "$ROOT/builder/build-iso.sh")" 2>/dev/null
  printf '%s\n' "${base_pkg_lists[@]##*/}"
)
[[ $other_x86 == $'omarchy-base.packages\nomarchy-other.packages' ]] \
  || fail "x86_64 should not include omarchy-other-aarch64.packages: $other_x86"

# --- live initramfs overlay -------------------------------------------------
source "$ROOT/builder/archiso-aarch64-mkinitcpio.sh"
cp "$ROOT/configs/airootfs/etc/mkinitcpio.conf.d/archiso.conf" "$fixture/archiso.conf"
configure_archiso_aarch64_mkinitcpio "$fixture/archiso.conf"
grep -Eq '^HOOKS=\(' "$fixture/archiso.conf" || fail "live HOOKS line lost"
grep -Eq 'microcode|memdisk' "$fixture/archiso.conf" && fail "x86-only hooks remain in the aarch64 live initramfs"
grep -Eq '^HOOKS=\(.*\bplymouth\b' "$fixture/archiso.conf" || fail "Plymouth is missing from the aarch64 live initramfs"
grep -q '^MODULES=(loop i2c_mt65xx i2c_tegra i2c_hid i2c_hid_acpi hid_generic hid_multitouch ' "$fixture/archiso.conf" || fail "loop and the early keyboard modules missing"
# A Snapdragon laptop's platform drivers, for a kernel that builds them as
# modules. Each is optional, so a kernel without one still gets its image.
live_modules=$(sed -n 's/^MODULES=(\(.*\))$/\1/p' "$fixture/archiso.conf")
for module in gcc-x1e80100 pinctrl-x1e80100 qnoc-x1e80100 gcc-glymur tcsrcc-glymur dispcc-glymur gpucc-glymur pinctrl-glymur qnoc-glymur thunderbolt phy-qcom-qmp-usb phy-qcom-m31-eusb2 spmi-pmic-arb i2c-qcom-geni i2c-hid-of dwc3-qcom dwc3-qcom-legacy phy-qcom-qmp-combo phy-nxp-ptn3222 samsung-emuec aux-hpd-bridge gpio-sbu-mux pwrseq-pcie-m2; do
  [[ " $live_modules " == *" $module? "* ]] || fail "the live initramfs lacks the Snapdragon platform driver $module"
done
[[ " $live_modules " != *" qcom_q6v5_pas"* ]] || fail "the live initramfs loads the DSP driver"
# A Raspberry Pi 5 reaches its USB ports only through the RP1.
for module in rp1_pci clk-rp1 pinctrl-rp1 sdhci-brcmstb; do
  [[ " $live_modules " == *" $module? "* ]] || fail "the live initramfs lacks the Raspberry Pi 5 driver $module"
done
# The efivarfs mount fails on Snapdragon until the live root loads the EFI
# variable driver; the hook that quiets it must run after base adds
# init_functions, and must match the line mkinitcpio actually writes.
live_hooks=$(sed -n 's/^HOOKS=(\(.*\))$/\1/p' "$fixture/archiso.conf")
[[ " $live_hooks " == *" base "*" omarchy_quiet_efivars "* ]] || fail "the efivarfs mount is not quieted after base: $live_hooks"
[[ " $live_hooks " != *" omarchy-radxa-orion-live "* ]] || fail "Orion live display hook leaked into plain aarch64 initramfs: $live_hooks"
for module in pwm_bl linlon_dp trilin_dpsub; do
  [[ " $live_modules " != *" $module"* ]] || fail "Orion driver $module leaked into plain aarch64 live MODULES"
done
# The --cix live initramfs adds omarchy-radxa-orion-live (still keeping Orion
# drivers out of unconditional MODULES) and omits Snapdragon platform modules.
cp "$ROOT/configs/airootfs/etc/mkinitcpio.conf.d/archiso.conf" "$fixture/archiso-cix.conf"
configure_archiso_aarch64_mkinitcpio "$fixture/archiso-cix.conf" 1
cix_hooks=$(sed -n 's/^HOOKS=(\(.*\))$/\1/p' "$fixture/archiso-cix.conf")
cix_modules=$(sed -n 's/^MODULES=(\(.*\))$/\1/p' "$fixture/archiso-cix.conf")
[[ " $cix_hooks " == *" base "*" omarchy-radxa-orion-live omarchy_quiet_efivars "* ]] \
  || fail "the --cix live hook order is wrong: $cix_hooks"
for module in pwm_bl linlon_dp trilin_dpsub gcc-x1e80100; do
  [[ " $cix_modules " != *" $module"* ]] || fail "unexpected module $module in --cix live MODULES: $cix_modules"
done
orion_hook_bundled=$(
  # shellcheck disable=SC2329 # invoked indirectly by sourced build()
  add_module() { printf 'mod:%s\n' "$1"; }
  # shellcheck source=/dev/null
  source "$ROOT/builder/radxa/live-display-install"
  build
)
[[ $orion_hook_bundled == $'mod:pwm_bl?\nmod:linlon_dp?\nmod:trilin_dpsub?' ]] \
  || fail "the Orion live install hook bundled unexpected items: $orion_hook_bundled"
# Live firmware pruning drops arm/ on plain aarch64 and keeps only arm/mali on --cix.
arm_fw_block=$(sed -n '/^  if \[\[ -d \$fw\/arm \]\]; then$/,/^  fi$/p' "$ROOT/configs/airootfs/root/customize_airootfs.sh")
[[ -n $arm_fw_block ]] || fail "could not find arm firmware pruning block in customize_airootfs.sh"
mkdir -p "$fixture/fw-plain/arm/mali/arch12.8" "$fixture/fw-plain/arm/other"
: >"$fixture/fw-plain/arm/mali/arch12.8/mali_csffw.bin"
: >"$fixture/fw-plain/arm/other/unused.bin"
printf 'linux-omarchy\n' >"$fixture/kernel-plain"
# shellcheck disable=SC2034 # read by the firmware pruning block run through eval
(fw="$fixture/fw-plain" OMARCHY_ISO_KERNEL_FILE="$fixture/kernel-plain"; eval "$arm_fw_block")
[[ ! -e "$fixture/fw-plain/arm" ]] || fail "plain aarch64 live firmware pruning kept arm/"
mkdir -p "$fixture/fw-cix/arm/mali/arch12.8" "$fixture/fw-cix/arm/other"
: >"$fixture/fw-cix/arm/mali/arch12.8/mali_csffw.bin"
: >"$fixture/fw-cix/arm/other/unused.bin"
printf 'linux-omarchy-cix\n' >"$fixture/kernel-cix"
# shellcheck disable=SC2034 # read by the firmware pruning block run through eval
(fw="$fixture/fw-cix" OMARCHY_ISO_KERNEL_FILE="$fixture/kernel-cix"; eval "$arm_fw_block")
[[ -f "$fixture/fw-cix/arm/mali/arch12.8/mali_csffw.bin" && ! -e "$fixture/fw-cix/arm/other" ]] \
  || fail "--cix live firmware pruning did not preserve arm/mali while dropping other arm/ blobs"

# A --thor live root carries raytone-thor-linux and its raytone-thor-firmware
# (nvidia/tegra264/vic.bin): the firmware pruning keeps the Tegra firmware there
# (marker /usr/share/omarchy-iso/linux-firmware-splits) and drops it on plain
# images.
fw_prune_block=$(sed -n '/^if \[\[ -d \$fw \]\]; then$/,/^fi$/p' "$ROOT/configs/airootfs/root/customize_airootfs.sh")
[[ -n $fw_prune_block ]] || fail "could not find the firmware pruning block in customize_airootfs.sh"
for variant in plain thor; do
  fw="$fixture/fw-nv-$variant"
  mkdir -p "$fw/nvidia/tegra264" "$fw/nvidia/gb100/gsp" "$fw/intel/iwlwifi"
  : >"$fw/nvidia/tegra264/vic.bin"
  : >"$fw/nvidia/gb100/gsp/gsp.bin"
  : >"$fw/intel/iwlwifi/iwlwifi.bin"
  marker="$fixture/splits-marker-$variant"
  if [[ $variant == thor ]]; then : >"$marker"; fi
  # shellcheck disable=SC2034 # fw is read by the pruning block run through eval
  (fw="$fw"; eval "${fw_prune_block//\/usr\/share\/omarchy-iso\/linux-firmware-splits/$marker}") >/dev/null
  [[ ! -e "$fw/intel/iwlwifi" && -f "$fw/nvidia/gb100/gsp/gsp.bin" ]] \
    || fail "firmware pruning ($variant) kept radio firmware or dropped GPU firmware"
  if [[ $variant == thor ]]; then
    [[ -f "$fw/nvidia/tegra264/vic.bin" ]] \
      || fail "--thor live firmware pruning removed raytone-thor-firmware's Tegra firmware"
  else
    [[ ! -e "$fw/nvidia/tegra264" ]] || fail "plain live firmware pruning kept Tegra firmware"
  fi
done

# The --thor live root cannot install linux-firmware-nvidia next to
# raytone-thor-firmware (both own nvidia/tegra264/vic.bin), so build-iso.sh
# stages the package in the live airootfs and customize_airootfs.sh unpacks its
# NVIDIA firmware there, leaving the Tegra paths to raytone-thor-firmware.
nvidia_fw_block=$(sed -n '/^if \[\[ -f \/usr\/share\/omarchy-iso\/linux-firmware-splits \]\]; then$/,/^fi$/p' "$ROOT/configs/airootfs/root/customize_airootfs.sh")
[[ -n $nvidia_fw_block ]] || fail "could not find the --thor NVIDIA firmware unpacking block in customize_airootfs.sh"
mkdir -p "$fixture/nv-stage" "$fixture/nv-root/usr/lib/firmware/nvidia/tegra264" \
  "$fixture/nv-src/usr/lib/firmware/nvidia/tegra264" "$fixture/nv-src/usr/lib/firmware/nvidia/gb100/gsp"
printf 'keep\n' >"$fixture/nv-root/usr/lib/firmware/nvidia/tegra264/vic.bin"
: >"$fixture/nv-src/usr/lib/firmware/nvidia/tegra264/vic.bin"
printf 'gsp\n' >"$fixture/nv-src/usr/lib/firmware/nvidia/gb100/gsp/gsp.bin"
nv_pkg="$fixture/nv-stage/linux-firmware-nvidia-20261124-1-any.pkg.tar.xz"
tar -cJf "$nv_pkg" -C "$fixture/nv-src" usr/lib/firmware/nvidia
: >"$fixture/nv-marker"
nv_block=${nvidia_fw_block//\/usr\/share\/omarchy-iso\/linux-firmware-splits/$fixture/nv-marker}
nv_block=${nv_block//\/usr\/share\/omarchy-iso\/linux-firmware-nvidia-/$fixture\/nv-stage\/linux-firmware-nvidia-}
nv_block=${nv_block//-C \//-C $fixture/nv-root}
(eval "$nv_block") || fail "the --thor NVIDIA firmware unpacking failed"
[[ -f "$fixture/nv-root/usr/lib/firmware/nvidia/gb100/gsp/gsp.bin" ]] \
  || fail "the --thor live root got no nouveau NVIDIA firmware from the staged package"
[[ $(cat "$fixture/nv-root/usr/lib/firmware/nvidia/tegra264/vic.bin") == keep ]] \
  || fail "the --thor NVIDIA firmware unpacking overwrote raytone-thor-firmware's Tegra firmware"
[[ ! -e $nv_pkg ]] || fail "the staged linux-firmware-nvidia package was not removed from the live root"
mkdir -p "$fixture/nv-empty-stage"
nv_empty=${nvidia_fw_block//\/usr\/share\/omarchy-iso\/linux-firmware-splits/$fixture/nv-marker}
nv_empty=${nv_empty//\/usr\/share\/omarchy-iso\/linux-firmware-nvidia-/$fixture\/nv-empty-stage\/linux-firmware-nvidia-}
nv_empty=${nv_empty//-C \//-C $fixture/nv-root}
if (eval "$nv_empty") >/dev/null 2>&1; then
  fail "the --thor NVIDIA firmware unpacking did not fail when no package was staged"
fi

# build-iso.sh stages the package into the live airootfs after the offline
# mirror is downloaded and before mkarchiso runs, so both the overlap and the
# plain mkarchiso path carry it.
stage_line=$(grep -n '^  install -Dm0644 "\$nvidia_firmware_pkg" "\$build_cache_dir/airootfs/usr/share/omarchy-iso/' "$ROOT/builder/build-iso.sh" | head -1 | cut -d: -f1)
[[ -n $stage_line ]] || fail "build-iso.sh does not stage linux-firmware-nvidia into the live airootfs"
overlap_line=$(grep -n '^if (( overlap_mkarchiso )); then$' "$ROOT/builder/build-iso.sh" | head -1 | cut -d: -f1)
download_line=$(grep -n '^if ! download_offline_packages -Sw; then$' "$ROOT/builder/build-iso.sh" | head -1 | cut -d: -f1)
[[ -n $overlap_line && -n $download_line ]] || fail "build-iso.sh no longer downloads the offline mirror or runs mkarchiso through overlap_mkarchiso"
(( download_line < stage_line && stage_line < overlap_line )) \
  || fail "the linux-firmware-nvidia staging ($stage_line) is not between the offline mirror download ($download_line) and mkarchiso ($overlap_line)"
grep -Fq 'if [[ -n ${OMARCHY_THOR:-} && $OMARCHY_ARCH == aarch64 ]]; then' <(sed -n "$((stage_line - 8)),$((stage_line))p" "$ROOT/builder/build-iso.sh") \
  || fail "the linux-firmware-nvidia staging is not limited to --thor aarch64 builds"
mkdir -p "$fixture/buildroot"
if [[ -f /usr/lib/initcpio/init_functions ]]; then
  cp /usr/lib/initcpio/init_functions "$fixture/buildroot/init_functions"
else
  printf '%s\n' '    if [ -e /sys/firmware/efi ]; then' \
    '        mount -t efivarfs efivarfs /sys/firmware/efi/efivars -o nosuid,nodev,noexec' '    fi' >"$fixture/buildroot/init_functions"
fi
(BUILDROOT="$fixture/buildroot" && source "$ROOT/builder/qualcomm/quiet-efivars-install" && build)
grep -Eq '^[[:space:]]*mount -t efivarfs .* 2>/dev/null$' "$fixture/buildroot/init_functions" || fail "the initramfs efivarfs mount still prints its error"
grep -Eq '^[[:space:]]*mount -t efivarfs .*noexec$' "$fixture/buildroot/init_functions" && fail "an efivarfs mount was left unquieted"

echo "aarch64 build overlay tests passed"
